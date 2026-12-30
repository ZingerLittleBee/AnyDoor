import AppKit
import Darwin
import Foundation
import Observation
import PluginInterface

@Observable @MainActor
final class LaunchdStore {
    enum PageMode: Equatable {
        case browse
        case detail(DetailTab)
        case quickCreate
    }

    enum DetailTab: Int, CaseIterable, Identifiable, Equatable {
        case plistXML = 1
        case logs = 2
        case envAndDiagnostics = 3

        var id: Int { rawValue }
    }

    enum FilterChip: String, CaseIterable, Identifiable, Equatable {
        case all
        case broken
        case running
        case scheduled
        case userAgents
        case systemDaemons

        var id: String { rawValue }
    }

    enum LogStreamFilter: String, CaseIterable, Identifiable, Equatable {
        case all
        case stdout
        case stderr

        var id: String { rawValue }
    }

    enum BrowseSection: String, CaseIterable, Identifiable, Equatable {
        case needsAttention
        case pinned
        case running
        case scheduledAndIdle
        case disabledAndUnloaded
        case appleSystem

        var id: String { rawValue }

        var titleKey: L10n.Key {
            switch self {
            case .needsAttention: return .sectionNeedsAttention
            case .pinned: return .sectionPinned
            case .running: return .sectionRunning
            case .scheduledAndIdle: return .sectionScheduledAndIdle
            case .disabledAndUnloaded: return .sectionDisabledAndUnloaded
            case .appleSystem: return .sectionAppleSystem
            }
        }
    }

    enum BrowseListItem: Identifiable {
        case header(BrowseSection, Int)
        case job(LaunchdJob)

        var id: String {
            switch self {
            case .header(let section, _): return "header:\(section.rawValue)"
            case .job(let job): return job.id
            }
        }
    }

    enum ActionKind: Equatable {
        case applyFix(LaunchdDiagnostic)
        case kickstart
        case load
        case unload
        case enable
        case disable
        case killTerm
        case togglePin
        case viewLogs
        case viewPlist
        case copyCommand
        case revealInFinder
        case deletePlist
        case savePlist(String)
    }

    struct QuickActionItem: Identifiable, Equatable {
        let id: String
        let title: String
        let symbol: String
        let shortcutDisplay: String?
        let isEnabled: Bool
        let isDestructive: Bool
        let kind: ActionKind
    }

    struct PendingConfirmation: Identifiable, Equatable {
        let id = UUID()
        let job: LaunchdJob
        let kind: ActionKind
        let title: String
        let message: String
        let commandPreview: String
        let confirmLabel: String
        let isDestructive: Bool
    }

    private struct FilterCacheKey: Equatable {
        let jobsRevision: UInt64
        let searchQuery: String
        let activeChip: FilterChip
        let pinnedLabels: [String]
    }

    private struct JobSummaryCache {
        let revision: UInt64
        let brokenJobs: [LaunchdJob]
        let runningCount: Int
        let scheduledCount: Int
        let chipCounts: [FilterChip: Int]
    }

    let hostContext: PluginHostContext
    let pinStore: LaunchdPinStore
    private let discoveryService: LaunchdDiscoveryService
    private let executor: LaunchdExecutor
    private let liveLogTailer: LaunchdLogStreamer.LiveLogTailer

    private(set) var jobs: [LaunchdJob] = [] {
        didSet {
            jobsRevision &+= 1
        }
    }
    private(set) var isLoading = false
    private(set) var hasLoadedOnce = false
    private(set) var lastRefreshAt: Date?
    private(set) var inFlightJobIDs: Set<String> = []

    var searchQuery = "" {
        didSet {
            if searchQuery != oldValue {
                reconcileSelectionAfterFilterChange()
            }
        }
    }
    var activeChip: FilterChip = .all {
        didSet {
            if activeChip != oldValue {
                reconcileSelectionAfterFilterChange()
            }
        }
    }

    var selectedJobID: String?
    var pageMode: PageMode = .browse

    var isActionMenuOpen = false
    var actionMenuQuery = "" {
        didSet {
            if actionMenuQuery != oldValue {
                actionMenuSelectedIndex = 0
            }
        }
    }
    var actionMenuSelectedIndex = 0
    var pendingConfirmation: PendingConfirmation?

    private(set) var detailSnapshot: LaunchdJobDetailSnapshot?
    private(set) var detailJobID: String?
    private(set) var isLoadingDetail = false
    private(set) var isLoadingUnifiedLogs = false
    var editablePlistXML = ""
    private(set) var originalPlistXML = ""
    private(set) var lintResult: LaunchdLintResult?
    private(set) var isValidatingXML = false

    private(set) var logEntries: [LaunchdLogEntry] = []
    var logStreamFilter: LogStreamFilter = .all
    var logSearchQuery = ""
    private(set) var isLiveStreamingLogs = false

    var quickCreateInput = ""
    var quickCreateDomain: LaunchdDomain = .userAgent
    var quickCreateCustomLabel = ""
    var quickCreateCustomName = ""
    private(set) var quickCreateDraft: LaunchdCreateDraft?
    private(set) var quickCreateLintResult: LaunchdLintResult?
    private(set) var isValidatingQuickCreate = false
    private(set) var isCreatingJob = false

    @ObservationIgnored private var acceptsMutations = false
    @ObservationIgnored private(set) var isPageVisible = false
    @ObservationIgnored private var isRefreshScheduled = false
    @ObservationIgnored private var activeMutationCount = 0
    @ObservationIgnored private var mutationDrainWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var unifiedLogsTask: Task<Void, Never>?
    @ObservationIgnored private var unifiedLogsLoadedJobID: String?
    @ObservationIgnored private var lintTask: Task<Void, Never>?
    @ObservationIgnored private var quickCreateLintTask: Task<Void, Never>?
    @ObservationIgnored private var liveLogTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRouteTarget: String?
    @ObservationIgnored private var liveLogCounter: Int = 0
    @ObservationIgnored private var jobsRevision: UInt64 = 0
    @ObservationIgnored private var cachedFilterKey: FilterCacheKey?
    @ObservationIgnored private var cachedFilteredJobs: [LaunchdJob] = []
    @ObservationIgnored private var cachedBrowseKey: FilterCacheKey?
    @ObservationIgnored private var cachedBrowseListItems: [BrowseListItem] = []
    @ObservationIgnored private var cachedOrderedVisibleJobs: [LaunchdJob] = []
    @ObservationIgnored private var cachedSummary: JobSummaryCache?
    @ObservationIgnored private var cachedJobsByIDRevision: UInt64?
    @ObservationIgnored private var cachedJobsByID: [String: LaunchdJob] = [:]
    @ObservationIgnored private var cachedTimeFormatter: DateFormatter?
    @ObservationIgnored private var cachedTimeFormatterLocaleID: String?
    @ObservationIgnored private(set) var filterComputeCount: Int = 0
    @ObservationIgnored private(set) var browseComputeCount: Int = 0

    init(
        hostContext: PluginHostContext,
        pinStore: LaunchdPinStore = LaunchdPinStore(),
        discoveryService: LaunchdDiscoveryService = LaunchdDiscoveryService(),
        executor: LaunchdExecutor? = nil
    ) {
        self.hostContext = hostContext
        self.pinStore = pinStore
        self.discoveryService = discoveryService
        self.executor = executor ?? LaunchdExecutor(runAppleScript: { source in
            try await hostContext.runAppleScript(source)
        })
        self.liveLogTailer = LaunchdLogStreamer.LiveLogTailer()
    }

    func setJobsForTesting(_ newJobs: [LaunchdJob]) {
        jobs = newJobs
        hasLoadedOnce = true
        lastRefreshAt = Date()
    }

    var isPlistDirty: Bool {
        !originalPlistXML.isEmpty && editablePlistXML != originalPlistXML
    }

    var brokenJobs: [LaunchdJob] {
        jobSummary().brokenJobs
    }

    var brokenCount: Int {
        jobSummary().brokenJobs.count
    }

    var runningCount: Int {
        jobSummary().runningCount
    }

    var scheduledCount: Int {
        jobSummary().scheduledCount
    }

    var pinnedJobs: [LaunchdJob] {
        let currentJobs = jobs
        let pinnedLabels = pinStore.pinnedLabels
        guard !pinnedLabels.isEmpty else { return [] }
        let byLabel = Dictionary(grouping: currentJobs, by: \.label)
        var result: [LaunchdJob] = []
        result.reserveCapacity(pinnedLabels.count)
        for label in pinnedLabels {
            if let matches = byLabel[label], let first = matches.first {
                result.append(first)
            }
        }
        return result
    }

    var selectedJob: LaunchdJob? {
        if let selectedJobID, let found = jobByID(selectedJobID) {
            return found
        }
        return orderedVisibleJobs.first
    }

    var chipCounts: [FilterChip: Int] {
        jobSummary().chipCounts
    }

    var filteredJobs: [LaunchdJob] {
        let currentJobs = jobs
        let query = searchQuery
        let chip = activeChip
        let pinned = pinStore.pinnedLabels
        let key = FilterCacheKey(
            jobsRevision: jobsRevision,
            searchQuery: query,
            activeChip: chip,
            pinnedLabels: pinned
        )
        if cachedFilterKey == key {
            return cachedFilteredJobs
        }
        let result = computeFilteredJobs(
            jobs: currentJobs,
            searchQuery: query,
            activeChip: chip,
            pinnedSet: Set(pinned)
        )
        cachedFilterKey = key
        cachedFilteredJobs = result
        filterComputeCount += 1
        return result
    }

    var browseListItems: [BrowseListItem] {
        ensureBrowseCache()
        return cachedBrowseListItems
    }

    var orderedVisibleJobs: [LaunchdJob] {
        ensureBrowseCache()
        return cachedOrderedVisibleJobs
    }

    private func jobSummary() -> JobSummaryCache {
        let currentJobs = jobs
        if let cachedSummary, cachedSummary.revision == jobsRevision {
            return cachedSummary
        }
        var broken: [LaunchdJob] = []
        var nonReadOnlyRunning = 0
        var nonReadOnlyScheduled = 0
        var allRunning = 0
        var allScheduled = 0
        var userAgents = 0
        var systemDaemons = 0

        for job in currentJobs {
            let readOnly = job.domain.isReadOnly
            if !readOnly && (job.status == .error || job.diagnostics.contains { $0.severity == .error }) {
                broken.append(job)
            }
            if job.status == .running {
                allRunning += 1
                if !readOnly {
                    nonReadOnlyRunning += 1
                }
            } else if job.status == .scheduled {
                allScheduled += 1
                if !readOnly {
                    nonReadOnlyScheduled += 1
                }
            }
            if job.domain == .userAgent {
                userAgents += 1
            } else if job.domain == .systemDaemon || job.domain == .globalAgent {
                systemDaemons += 1
            }
        }

        let counts: [FilterChip: Int] = [
            .all: currentJobs.count,
            .broken: broken.count,
            .running: allRunning,
            .scheduled: allScheduled,
            .userAgents: userAgents,
            .systemDaemons: systemDaemons,
        ]
        let summary = JobSummaryCache(
            revision: jobsRevision,
            brokenJobs: broken,
            runningCount: nonReadOnlyRunning,
            scheduledCount: nonReadOnlyScheduled,
            chipCounts: counts
        )
        cachedSummary = summary
        return summary
    }

    private func jobByID(_ id: String) -> LaunchdJob? {
        let currentJobs = jobs
        if cachedJobsByIDRevision != jobsRevision {
            var map: [String: LaunchdJob] = [:]
            map.reserveCapacity(currentJobs.count)
            for job in currentJobs where map[job.id] == nil {
                map[job.id] = job
            }
            cachedJobsByID = map
            cachedJobsByIDRevision = jobsRevision
        }
        return cachedJobsByID[id]
    }

    private func ensureBrowseCache() {
        let currentJobs = jobs
        let query = searchQuery
        let chip = activeChip
        let pinned = pinStore.pinnedLabels
        let key = FilterCacheKey(
            jobsRevision: jobsRevision,
            searchQuery: query,
            activeChip: chip,
            pinnedLabels: pinned
        )
        if cachedBrowseKey == key {
            return
        }

        let pinnedSet = Set(pinned)
        let matching: [LaunchdJob]
        if cachedFilterKey == key {
            matching = cachedFilteredJobs
        } else {
            matching = computeFilteredJobs(
                jobs: currentJobs,
                searchQuery: query,
                activeChip: chip,
                pinnedSet: pinnedSet
            )
            cachedFilterKey = key
            cachedFilteredJobs = matching
            filterComputeCount += 1
        }

        var buckets: [BrowseSection: [LaunchdJob]] = [:]
        for section in BrowseSection.allCases {
            buckets[section] = []
        }

        for job in matching {
            let section = sectionForJob(job, pinnedSet: pinnedSet)
            buckets[section, default: []].append(job)
        }

        var items: [BrowseListItem] = []
        items.reserveCapacity(matching.count + BrowseSection.allCases.count)
        var ordered: [LaunchdJob] = []
        ordered.reserveCapacity(matching.count)

        for section in BrowseSection.allCases {
            let group = (buckets[section] ?? []).sorted { lhs, rhs in
                let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if cmp == .orderedSame {
                    return lhs.label < rhs.label
                }
                return cmp == .orderedAscending
            }
            guard !group.isEmpty else { continue }
            items.append(.header(section, group.count))
            for job in group {
                items.append(.job(job))
                ordered.append(job)
            }
        }

        cachedBrowseKey = key
        cachedBrowseListItems = items
        cachedOrderedVisibleJobs = ordered
        browseComputeCount += 1
    }

    var filteredLogEntries: [LaunchdLogEntry] {
        let query = logSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return logEntries.filter { entry in
            switch logStreamFilter {
            case .all: break
            case .stdout: if entry.stream != .stdout { return false }
            case .stderr: if entry.stream != .stderr { return false }
            }
            guard !query.isEmpty else { return true }
            return entry.text.lowercased().contains(query)
        }
    }

    var availableQuickActions: [QuickActionItem] {
        guard let job = selectedJob else { return [] }
        let readOnly = job.domain.isReadOnly
        let isPinned = pinStore.isPinned(job.label)
        var actions: [QuickActionItem] = []

        if let fixable = job.diagnostics.first(where: { $0.fix != .none }) {
            actions.append(QuickActionItem(
                id: "applyFix",
                title: L(hostContext, .actionApplyFix),
                symbol: "wrench.and.screwdriver",
                shortcutDisplay: "⌘⇧F",
                isEnabled: !readOnly,
                isDestructive: false,
                kind: .applyFix(fixable)
            ))
        }

        actions.append(QuickActionItem(
            id: "kickstart",
            title: L(hostContext, .actionKickstart),
            symbol: "play.fill",
            shortcutDisplay: "⌘R",
            isEnabled: !readOnly,
            isDestructive: false,
            kind: .kickstart
        ))

        if job.loaded {
            actions.append(QuickActionItem(
                id: "unload",
                title: L(hostContext, .actionUnload),
                symbol: "stop.circle",
                shortcutDisplay: "⌘L",
                isEnabled: !readOnly,
                isDestructive: true,
                kind: .unload
            ))
        } else {
            actions.append(QuickActionItem(
                id: "load",
                title: L(hostContext, .actionLoad),
                symbol: "arrow.up.circle",
                shortcutDisplay: "⌘L",
                isEnabled: !readOnly,
                isDestructive: false,
                kind: .load
            ))
        }

        if job.enabled {
            actions.append(QuickActionItem(
                id: "disable",
                title: L(hostContext, .actionDisable),
                symbol: "nosign",
                shortcutDisplay: "⌘E",
                isEnabled: !readOnly,
                isDestructive: false,
                kind: .disable
            ))
        } else {
            actions.append(QuickActionItem(
                id: "enable",
                title: L(hostContext, .actionEnable),
                symbol: "checkmark.circle",
                shortcutDisplay: "⌘E",
                isEnabled: !readOnly,
                isDestructive: false,
                kind: .enable
            ))
        }

        if job.status == .running {
            actions.append(QuickActionItem(
                id: "killTerm",
                title: L(hostContext, .actionKillTerm),
                symbol: "bolt.slash",
                shortcutDisplay: nil,
                isEnabled: !readOnly,
                isDestructive: true,
                kind: .killTerm
            ))
        }

        actions.append(QuickActionItem(
            id: "togglePin",
            title: L(hostContext, isPinned ? .actionUnpin : .actionPin),
            symbol: isPinned ? "pin.slash" : "pin",
            shortcutDisplay: "⌘P",
            isEnabled: true,
            isDestructive: false,
            kind: .togglePin
        ))

        actions.append(QuickActionItem(
            id: "viewLogs",
            title: L(hostContext, .actionViewLogs),
            symbol: "doc.text.magnifyingglass",
            shortcutDisplay: "⌘2",
            isEnabled: true,
            isDestructive: false,
            kind: .viewLogs
        ))

        actions.append(QuickActionItem(
            id: "viewPlist",
            title: L(hostContext, .actionViewPlist),
            symbol: "chevron.left.forwardslash.chevron.right",
            shortcutDisplay: "↵",
            isEnabled: true,
            isDestructive: false,
            kind: .viewPlist
        ))

        actions.append(QuickActionItem(
            id: "copyCommand",
            title: L(hostContext, .actionCopyCommand),
            symbol: "terminal",
            shortcutDisplay: "⌘C",
            isEnabled: true,
            isDestructive: false,
            kind: .copyCommand
        ))

        actions.append(QuickActionItem(
            id: "revealInFinder",
            title: L(hostContext, .actionRevealInFinder),
            symbol: "folder",
            shortcutDisplay: "⌘⇧R",
            isEnabled: true,
            isDestructive: false,
            kind: .revealInFinder
        ))

        actions.append(QuickActionItem(
            id: "deletePlist",
            title: L(hostContext, .actionDeletePlist),
            symbol: "trash",
            shortcutDisplay: "⌘⌫",
            isEnabled: !readOnly,
            isDestructive: true,
            kind: .deletePlist
        ))

        let q = actionMenuQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return actions }
        return actions.filter { $0.title.lowercased().contains(q) || $0.id.lowercased().contains(q) }
    }

    func activate() {
        acceptsMutations = true
        pinStore.reload()
    }

    func deactivate() async {
        acceptsMutations = false
        isPageVisible = false
        isRefreshScheduled = false
        stopLiveLogStreamingSync()
        await liveLogTailer.stop()
        refreshTask?.cancel()
        refreshTask = nil
        detailTask?.cancel()
        detailTask = nil
        unifiedLogsTask?.cancel()
        unifiedLogsTask = nil
        unifiedLogsLoadedJobID = nil
        isLoadingUnifiedLogs = false
        lintTask?.cancel()
        lintTask = nil
        quickCreateLintTask?.cancel()
        quickCreateLintTask = nil
        pendingConfirmation = nil
        isActionMenuOpen = false
        await waitForMutationsToDrain()
    }

    func reconcileAfterImport() {
        pinStore.reload()
    }

    func handlePageAppear(route: String?) {
        isPageVisible = true
        applyRoute(route)
    }

    func handlePageDisappear() {
        isPageVisible = false
        stopLiveLogStreamingSync()
        isActionMenuOpen = false
        pendingConfirmation = nil
        detailTask?.cancel()
        detailTask = nil
        unifiedLogsTask?.cancel()
        unifiedLogsTask = nil
        isLoadingUnifiedLogs = false
        lintTask?.cancel()
        quickCreateLintTask?.cancel()
    }

    func refreshIfStale(maxAge: TimeInterval = 12) {
        if let lastRefreshAt, Date().timeIntervalSince(lastRefreshAt) < maxAge, hasLoadedOnce {
            return
        }
        guard refreshTask == nil, !isRefreshScheduled else { return }
        isRefreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isRefreshScheduled = false
            await self.refresh(force: false)
        }
    }

    func refresh(force: Bool = false) async {
        if let existing = refreshTask, !force {
            await existing.value
            return
        }
        refreshTask?.cancel()
        isRefreshScheduled = false
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.isLoading = true
            defer {
                self.isLoading = false
                self.refreshTask = nil
            }
            let discovered = await self.discoveryService.discoverAll()
            guard !Task.isCancelled else { return }
            self.jobs = discovered
            self.hasLoadedOnce = true
            self.lastRefreshAt = Date()

            guard self.isPageVisible else { return }

            if let target = self.pendingRouteTarget {
                if let matched = self.findJob(matchingRouteTarget: target) {
                    self.pendingRouteTarget = nil
                    self.selectedJobID = matched.id
                    self.loadDetail(for: matched, immediate: true)
                    return
                }
            }

            if let currentID = self.selectedJobID,
               let updated = self.jobByID(currentID) {
                let hasUnsavedXMLEdit = self.detailJobID == updated.id && self.editablePlistXML != self.originalPlistXML
                if !hasUnsavedXMLEdit && (force || self.detailJobID != updated.id || self.pageMode != .browse) {
                    self.loadDetail(for: updated, immediate: true)
                }
            } else if let first = self.orderedVisibleJobs.first {
                self.selectedJobID = first.id
                self.loadDetail(for: first, immediate: false)
            } else {
                self.selectedJobID = nil
                self.detailSnapshot = nil
                self.detailJobID = nil
            }
        }
        refreshTask = task
        await task.value
    }

    func applyRoute(_ route: String?) {
        isActionMenuOpen = false
        pendingConfirmation = nil
        stopLiveLogStreamingSync()

        guard let route, !route.isEmpty else {
            pageMode = .browse
            if selectedJobID == nil, let first = orderedVisibleJobs.first {
                selectedJobID = first.id
                loadDetail(for: first, immediate: false)
            } else if let job = selectedJob {
                loadDetail(for: job, immediate: false)
            }
            return
        }

        if route == "create" {
            enterQuickCreate()
            return
        }

        if route.hasPrefix("job:") {
            let target = String(route.dropFirst(4))
            searchQuery = ""
            activeChip = .all
            pageMode = .browse
            if let matched = findJob(matchingRouteTarget: target) {
                pendingRouteTarget = nil
                selectedJobID = matched.id
                loadDetail(for: matched, immediate: true)
            } else {
                pendingRouteTarget = target
            }
        }
    }

    func selectJob(_ job: LaunchdJob, immediate: Bool = false) {
        if selectedJobID != job.id {
            stopLiveLogStreamingSync()
            unifiedLogsTask?.cancel()
            unifiedLogsTask = nil
            isLoadingUnifiedLogs = false
            selectedJobID = job.id
        }
        loadDetail(for: job, immediate: immediate)
    }

    func openDetail(tab: DetailTab = .plistXML) {
        guard let job = selectedJob else { return }
        isActionMenuOpen = false
        pageMode = .detail(tab)
        if detailJobID != job.id || detailSnapshot == nil {
            loadDetail(for: job, immediate: true)
        } else if tab == .plistXML && lintResult == nil && !editablePlistXML.isEmpty {
            scheduleXMLLint(editablePlistXML)
        } else if tab == .logs {
            loadUnifiedLogsIfNeeded(for: job)
        }
        if tab != .logs {
            stopLiveLogStreamingSync()
            unifiedLogsTask?.cancel()
            unifiedLogsTask = nil
            isLoadingUnifiedLogs = false
        }
    }

    func switchDetailTab(_ tab: DetailTab) {
        guard case .detail = pageMode else {
            openDetail(tab: tab)
            return
        }
        if tab != .logs {
            stopLiveLogStreamingSync()
            unifiedLogsTask?.cancel()
            unifiedLogsTask = nil
            isLoadingUnifiedLogs = false
        }
        pageMode = .detail(tab)
        if tab == .plistXML && lintResult == nil && !editablePlistXML.isEmpty {
            scheduleXMLLint(editablePlistXML)
        } else if tab == .logs, let job = selectedJob {
            if detailJobID == job.id && detailSnapshot != nil {
                loadUnifiedLogsIfNeeded(for: job)
            } else if detailJobID != job.id {
                loadDetail(for: job, immediate: true)
            }
        }
    }

    func returnToBrowse() {
        stopLiveLogStreamingSync()
        unifiedLogsTask?.cancel()
        unifiedLogsTask = nil
        isLoadingUnifiedLogs = false
        isActionMenuOpen = false
        pendingConfirmation = nil
        pageMode = .browse
    }

    func enterQuickCreate() {
        stopLiveLogStreamingSync()
        unifiedLogsTask?.cancel()
        unifiedLogsTask = nil
        isLoadingUnifiedLogs = false
        isActionMenuOpen = false
        pendingConfirmation = nil
        pageMode = .quickCreate
        if quickCreateInput.isEmpty {
            quickCreateInput = L(hostContext, .quickCreateExample1)
        }
        rebuildQuickCreateDraft()
    }

    func applyQuickCreateTemplate(_ template: LaunchdTemplate) {
        let isZh = hostContext.effectiveLocale.identifier.lowercased().hasPrefix("zh")
        quickCreateInput = isZh ? template.sampleInputZh : template.sampleInputEn
        quickCreateCustomLabel = ""
        quickCreateCustomName = ""
        rebuildQuickCreateDraft()
    }

    func rebuildQuickCreateDraft() {
        let trimmed = quickCreateInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            quickCreateDraft = nil
            quickCreateLintResult = nil
            return
        }
        let uid = getuid()
        let username = NSUserName()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let draft = LaunchdNaturalLanguageParser.parse(
            input: trimmed,
            domain: quickCreateDomain,
            customLabel: quickCreateCustomLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            customName: quickCreateCustomName.trimmingCharacters(in: .whitespacesAndNewlines),
            uid: uid,
            username: username,
            homeDirectory: home
        )
        quickCreateDraft = draft
        scheduleQuickCreateLint(draft.plistXML)
    }

    func submitQuickCreate() {
        guard acceptsMutations, !isCreatingJob, let draft = quickCreateDraft else { return }
        if let lint = quickCreateLintResult, !lint.isValid {
            hostContext.showToast(.failure(L(hostContext, .errorInvalidPlist, lint.errors.joined(separator: "; "))))
            return
        }
        isCreatingJob = true
        beginMutation()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isCreatingJob = false
                self.endMutation()
            }
            do {
                _ = try await self.executor.createAndBootstrap(draft)
                self.hostContext.showToast(.success(L(self.hostContext, .toastJobCreated, draft.label)))
                self.quickCreateInput = ""
                self.quickCreateCustomLabel = ""
                self.quickCreateCustomName = ""
                self.quickCreateDraft = nil
                self.pageMode = .browse
                self.searchQuery = ""
                self.activeChip = .all
                self.pendingRouteTarget = draft.label
                await self.refresh(force: true)
            } catch {
                self.handleError(error)
            }
        }
    }

    func updateEditablePlistXML(_ newXML: String) {
        editablePlistXML = newXML
        scheduleXMLLint(newXML)
    }

    func revertEditablePlistXML() {
        editablePlistXML = originalPlistXML
        scheduleXMLLint(originalPlistXML)
    }

    func applyEditedPlistXML() {
        guard let job = selectedJob, !job.domain.isReadOnly else { return }
        requestAction(.savePlist(editablePlistXML), for: job)
    }

    func toggleLiveLogStreaming() {
        if isLiveStreamingLogs {
            stopLiveLogStreamingSync()
        } else {
            startLiveLogStreaming()
        }
    }

    func startLiveLogStreaming() {
        guard let job = selectedJob else { return }
        guard job.stdoutPath != nil || job.stderrPath != nil else { return }
        stopLiveLogStreamingSync()
        isLiveStreamingLogs = true
        let stdoutPath = job.stdoutPath
        let stderrPath = job.stderrPath
        liveLogTask = Task { [weak self] in
            guard let self else { return }
            await self.liveLogTailer.start(
                stdoutPath: stdoutPath,
                stderrPath: stderrPath,
                onLines: { [weak self] entries in
                    Task { @MainActor in
                        self?.appendLiveLogEntries(entries)
                    }
                }
            )
        }
    }

    func stopLiveLogStreamingSync() {
        isLiveStreamingLogs = false
        liveLogTask?.cancel()
        liveLogTask = nil
        let tailer = liveLogTailer
        Task {
            await tailer.stop()
        }
    }

    func toggleActionMenu() {
        guard selectedJob != nil else { return }
        if isActionMenuOpen {
            isActionMenuOpen = false
        } else {
            actionMenuQuery = ""
            actionMenuSelectedIndex = 0
            isActionMenuOpen = true
        }
    }

    func executeQuickAction(_ item: QuickActionItem) {
        guard item.isEnabled, let job = selectedJob else { return }
        isActionMenuOpen = false
        requestAction(item.kind, for: job)
    }

    func requestAction(_ kind: ActionKind, for job: LaunchdJob) {
        switch kind {
        case .togglePin:
            let pinned = pinStore.togglePin(job.label)
            hostContext.showToast(.success(L(hostContext, pinned ? .toastPinned : .toastUnpinned, job.displayName)))
            return
        case .viewLogs:
            selectJob(job, immediate: true)
            openDetail(tab: .logs)
            return
        case .viewPlist:
            selectJob(job, immediate: true)
            openDetail(tab: .plistXML)
            return
        case .copyCommand:
            copyToClipboard(primaryCommand(for: job))
            return
        case .revealInFinder:
            Task {
                await executor.revealInFinder(job)
            }
            return
        default:
            break
        }

        if job.domain.isReadOnly {
            hostContext.showToast(.failure(L(hostContext, .errorSipProtected, job.label)))
            return
        }

        if let confirmation = makeConfirmationIfNeeded(kind: kind, job: job) {
            pendingConfirmation = confirmation
            return
        }

        performConfirmedAction(kind, for: job)
    }

    func confirmPendingAction() {
        guard let pending = pendingConfirmation else { return }
        pendingConfirmation = nil
        performConfirmedAction(pending.kind, for: pending.job)
    }

    func cancelPendingAction() {
        pendingConfirmation = nil
    }

    func toggleLoadFromPopover(for job: LaunchdJob, targetLoaded: Bool) {
        guard !job.domain.isReadOnly else { return }
        performConfirmedAction(targetLoaded ? .load : .unload, for: job)
    }

    func kickstartFromPopover(for job: LaunchdJob) {
        guard !job.domain.isReadOnly else { return }
        performConfirmedAction(.kickstart, for: job)
    }

    func copyToClipboard(_ text: String, toastKey: L10n.Key = .toastCopied) {
        hostContext.pasteboardSelfWrite { pasteboard in
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
        hostContext.showToast(.success(L(hostContext, toastKey)))
    }

    func clearFilters() {
        searchQuery = ""
        activeChip = .all
    }

    func handleKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String?,
        isComposing: Bool,
        context: PluginPalettePageContext
    ) -> Bool {
        if isComposing {
            return false
        }

        let mods = modifiers.intersection([.command, .shift, .option, .control])

        if pendingConfirmation != nil {
            if keyCode == 53 {
                cancelPendingAction()
                return true
            }
            if keyCode == 36 || keyCode == 76 {
                confirmPendingAction()
                return true
            }
            return true
        }

        if isActionMenuOpen {
            if keyCode == 53 {
                isActionMenuOpen = false
                return true
            }
            if keyCode == 126 {
                moveActionMenuSelection(delta: -1)
                return true
            }
            if keyCode == 125 {
                moveActionMenuSelection(delta: 1)
                return true
            }
            if keyCode == 36 || keyCode == 76 {
                let actions = availableQuickActions
                if actions.indices.contains(actionMenuSelectedIndex) {
                    executeQuickAction(actions[actionMenuSelectedIndex])
                }
                return true
            }
            if mods == .command && keyCode == 40 {
                isActionMenuOpen = false
                return true
            }
            return false
        }

        if mods == .command && keyCode == 40 {
            if case .quickCreate = pageMode {
                return false
            }
            toggleActionMenu()
            return true
        }

        switch pageMode {
        case .quickCreate:
            if keyCode == 53 && mods.isEmpty {
                returnToBrowse()
                return true
            }
            if mods == .command && (keyCode == 36 || keyCode == 76) {
                submitQuickCreate()
                return true
            }
            return false

        case .detail(let tab):
            if keyCode == 53 && mods.isEmpty {
                returnToBrowse()
                return true
            }
            if mods == .command {
                switch keyCode {
                case 18:
                    switchDetailTab(.plistXML)
                    return true
                case 19:
                    switchDetailTab(.logs)
                    return true
                case 20:
                    switchDetailTab(.envAndDiagnostics)
                    return true
                case 15:
                    if let job = selectedJob { requestAction(.kickstart, for: job) }
                    return true
                case 1:
                    if tab == .plistXML && isPlistDirty && (lintResult?.isValid ?? true) {
                        applyEditedPlistXML()
                        return true
                    }
                    return false
                case 35:
                    if let job = selectedJob { requestAction(.togglePin, for: job) }
                    return true
                case 37:
                    if let job = selectedJob { requestAction(job.loaded ? .unload : .load, for: job) }
                    return true
                case 14:
                    if let job = selectedJob { requestAction(job.enabled ? .disable : .enable, for: job) }
                    return true
                default:
                    break
                }
            }
            if mods == [.command, .shift] {
                if keyCode == 3, let job = selectedJob, let fixable = job.diagnostics.first(where: { $0.fix != .none }) {
                    requestAction(.applyFix(fixable), for: job)
                    return true
                }
                if keyCode == 15, let job = selectedJob {
                    requestAction(.revealInFinder, for: job)
                    return true
                }
            }
            return false

        case .browse:
            if keyCode == 53 && mods.isEmpty {
                if !searchQuery.isEmpty {
                    searchQuery = ""
                } else {
                    context.popPage()
                }
                return true
            }
            if mods.isEmpty {
                if keyCode == 126 {
                    moveJobSelection(delta: -1)
                    return true
                }
                if keyCode == 125 {
                    moveJobSelection(delta: 1)
                    return true
                }
                if keyCode == 36 || keyCode == 76 {
                    if selectedJob != nil {
                        openDetail(tab: .plistXML)
                    }
                    return true
                }
            }
            if mods == .command {
                switch keyCode {
                case 45:
                    enterQuickCreate()
                    return true
                case 15:
                    if let job = selectedJob { requestAction(.kickstart, for: job) }
                    return true
                case 14:
                    if let job = selectedJob { requestAction(job.enabled ? .disable : .enable, for: job) }
                    return true
                case 37:
                    if let job = selectedJob { requestAction(job.loaded ? .unload : .load, for: job) }
                    return true
                case 35:
                    if let job = selectedJob { requestAction(.togglePin, for: job) }
                    return true
                case 18:
                    openDetail(tab: .plistXML)
                    return true
                case 19:
                    openDetail(tab: .logs)
                    return true
                case 20:
                    openDetail(tab: .envAndDiagnostics)
                    return true
                case 8:
                    if !hasSelectedTextInActiveResponder(), let job = selectedJob {
                        requestAction(.copyCommand, for: job)
                        return true
                    }
                    return false
                case 51:
                    if searchQuery.isEmpty, let job = selectedJob {
                        requestAction(.deletePlist, for: job)
                        return true
                    }
                    return false
                default:
                    break
                }
            }
            if mods == [.command, .shift] {
                if keyCode == 3, let job = selectedJob, let fixable = job.diagnostics.first(where: { $0.fix != .none }) {
                    requestAction(.applyFix(fixable), for: job)
                    return true
                }
                if keyCode == 15, let job = selectedJob {
                    requestAction(.revealInFinder, for: job)
                    return true
                }
            }
            return false
        }
    }

    func statusTitle(for status: LaunchdJobStatus) -> String {
        switch status {
        case .running: return L(hostContext, .statusRunning)
        case .scheduled: return L(hostContext, .statusScheduled)
        case .idle: return L(hostContext, .statusIdle)
        case .error: return L(hostContext, .statusError)
        case .disabled: return L(hostContext, .statusDisabled)
        case .unloaded: return L(hostContext, .statusUnloaded)
        }
    }

    func domainTitle(for domain: LaunchdDomain) -> String {
        switch domain {
        case .userAgent: return L(hostContext, .domainUserAgent)
        case .globalAgent: return L(hostContext, .domainGlobalAgent)
        case .systemDaemon: return L(hostContext, .domainSystemDaemon)
        case .appleSystem: return L(hostContext, .domainAppleSystem)
        }
    }

    func privilegeTitle(for domain: LaunchdDomain) -> String {
        if domain.isReadOnly {
            return L(hostContext, .privilegeSipReadOnly)
        }
        if domain.requiresAdminForPlistWrite || domain.requiresAdminForLifecycle {
            return L(hostContext, .privilegeAdmin)
        }
        return L(hostContext, .privilegeUser)
    }

    func filterChipTitle(for chip: FilterChip) -> String {
        switch chip {
        case .all: return L(hostContext, .filterAll)
        case .broken: return L(hostContext, .filterBroken)
        case .running: return L(hostContext, .filterRunning)
        case .scheduled: return L(hostContext, .filterScheduled)
        case .userAgents: return L(hostContext, .filterUserAgents)
        case .systemDaemons: return L(hostContext, .filterSystemDaemons)
        }
    }

    func scheduleSummary(for job: LaunchdJob) -> String {
        switch job.scheduleKind {
        case .keepAlive:
            return L(hostContext, .scheduleKeepAlive)
        case .onDemand:
            return L(hostContext, .scheduleOnDemand)
        case .interval:
            let secs = job.intervalSeconds ?? 0
            if secs > 0 && secs % 3600 == 0 {
                return L(hostContext, .scheduleEveryHours, secs / 3600)
            }
            if secs > 0 && secs % 60 == 0 {
                return L(hostContext, .scheduleEveryMinutes, secs / 60)
            }
            return L(hostContext, .scheduleEverySeconds, secs)
        case .watchPaths:
            return L(hostContext, .scheduleWatchPaths, max(job.watchPaths.count, 1))
        case .calendar:
            if let first = job.calendarIntervals.first, let hour = first.hour {
                let minute = first.minute ?? 0
                let timeStr = String(format: "%02d:%02d", hour, minute)
                if let weekday = first.weekday {
                    return L(hostContext, .scheduleWeeklyAt, weekdayName(weekday), timeStr)
                }
                return L(hostContext, .scheduleDailyAt, timeStr)
            }
            return L(hostContext, .scheduleCalendar)
        }
    }

    func diagnosticTitle(for diagnostic: LaunchdDiagnostic) -> String {
        let fallback: L10n.Key
        switch diagnostic.code {
        case .exit127MissingBinary: fallback = .diagnosticExit127
        case .exit126NotExecutable: fallback = .diagnosticExit126
        case .exit78CrashLoop: fallback = .diagnosticExit78
        case .badPlistPermissions: fallback = .diagnosticBadPlistPerms
        case .invalidPlistSyntax: fallback = .diagnosticInvalidPlist
        case .exitNonZero: fallback = .diagnosticExitNonZero
        }
        return LRaw(hostContext, diagnostic.titleKey, fallback: fallback)
    }

    func nextRunFormatted(for date: Date?) -> String {
        guard let date else { return "—" }
        let locale = hostContext.effectiveLocale
        let formatter: DateFormatter
        if let cached = cachedTimeFormatter, cachedTimeFormatterLocaleID == locale.identifier {
            formatter = cached
        } else {
            let newFormatter = DateFormatter()
            newFormatter.locale = locale
            newFormatter.dateStyle = .none
            newFormatter.timeStyle = .short
            cachedTimeFormatter = newFormatter
            cachedTimeFormatterLocaleID = locale.identifier
            formatter = newFormatter
        }
        let timeString = formatter.string(from: date)
        let diff = Int(date.timeIntervalSinceNow)
        if diff > 0 && diff < 3600 {
            let mins = max(1, diff / 60)
            return "\(timeString) (\(mins)m)"
        }
        return timeString
    }

    func primaryCommand(for job: LaunchdJob) -> String {
        if job.domain.isReadOnly {
            return LaunchdCommandBuilder.command(for: .print, job: job)
        }
        if job.loaded {
            return LaunchdCommandBuilder.command(for: .kickstart, job: job)
        }
        return LaunchdCommandBuilder.command(for: .bootstrap, job: job)
    }

    func logsCommand(for job: LaunchdJob) -> String {
        LaunchdCommandBuilder.command(for: .logs(stream: logStreamFilter.rawValue), job: job)
    }

    func compactMetaTag(for job: LaunchdJob) -> String {
        if let code = job.lastExitCode, code != 0 {
            return L(hostContext, .previewExitLabel, Int(code))
        }
        if let pid = job.pid, pid > 0 {
            return L(hostContext, .previewPidLabel, Int(pid))
        }
        if let next = job.nextRunAt {
            return nextRunFormatted(for: next)
        }
        return job.domainTarget
    }

    private func loadDetail(for job: LaunchdJob, immediate: Bool) {
        guard isPageVisible else { return }
        detailTask?.cancel()
        unifiedLogsTask?.cancel()
        unifiedLogsTask = nil
        unifiedLogsLoadedJobID = nil
        isLoadingUnifiedLogs = false
        detailJobID = job.id
        isLoadingDetail = true
        let expectedID = job.id
        let shouldFetchUnifiedLogs = (pageMode == .detail(.logs))
        detailTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if !immediate {
                try? await Task.sleep(for: .milliseconds(70))
                guard !Task.isCancelled else { return }
            }
            guard self.isPageVisible else { return }
            let snapshot = await self.discoveryService.inspectDetail(
                for: job,
                includeUnifiedLogs: shouldFetchUnifiedLogs
            )
            guard !Task.isCancelled, self.isPageVisible, self.detailJobID == expectedID else { return }
            self.detailSnapshot = snapshot
            self.originalPlistXML = snapshot.plistXML
            self.editablePlistXML = snapshot.plistXML
            self.lintResult = nil
            self.isLoadingDetail = false
            self.rebuildInitialLogs(from: snapshot)
            if shouldFetchUnifiedLogs {
                self.unifiedLogsLoadedJobID = expectedID
            } else if case .detail(.logs) = self.pageMode {
                self.loadUnifiedLogsIfNeeded(for: job)
            }
            if case .detail(.plistXML) = self.pageMode {
                self.scheduleXMLLint(snapshot.plistXML)
            }
        }
    }

    private func loadUnifiedLogsIfNeeded(for job: LaunchdJob) {
        guard isPageVisible, case .detail(.logs) = pageMode else { return }
        guard unifiedLogsLoadedJobID != job.id else { return }
        guard logEntries.isEmpty else {
            unifiedLogsLoadedJobID = job.id
            return
        }
        if hasExistingLogFiles(for: job) {
            unifiedLogsLoadedJobID = job.id
            return
        }
        unifiedLogsTask?.cancel()
        let expectedID = job.id
        isLoadingUnifiedLogs = true
        unifiedLogsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.detailJobID == expectedID {
                    self.isLoadingUnifiedLogs = false
                }
            }
            let lines = await self.discoveryService.fetchUnifiedLogs(for: job)
            guard !Task.isCancelled,
                  self.isPageVisible,
                  self.detailJobID == expectedID,
                  case .detail(.logs) = self.pageMode
            else {
                return
            }
            self.unifiedLogsLoadedJobID = expectedID
            guard !lines.isEmpty else { return }
            if let current = self.detailSnapshot, current.label == job.label {
                let updated = LaunchdJobDetailSnapshot(
                    label: current.label,
                    plistXML: current.plistXML,
                    runtimeState: current.runtimeState,
                    blameReason: current.blameReason,
                    spawnCount: current.spawnCount,
                    runtimeEnvironment: current.runtimeEnvironment,
                    rawPrintOutput: current.rawPrintOutput,
                    stdoutLines: lines,
                    stderrLines: current.stderrLines
                )
                self.detailSnapshot = updated
                self.rebuildInitialLogs(from: updated)
            }
        }
    }

    private func hasExistingLogFiles(for job: LaunchdJob) -> Bool {
        let fm = FileManager.default
        if let outPath = job.stdoutPath {
            let expanded = NSString(string: outPath).expandingTildeInPath
            if fm.fileExists(atPath: expanded) {
                return true
            }
        }
        if let errPath = job.stderrPath {
            let expanded = NSString(string: errPath).expandingTildeInPath
            if fm.fileExists(atPath: expanded) {
                return true
            }
        }
        return false
    }

    private func rebuildInitialLogs(from snapshot: LaunchdJobDetailSnapshot) {
        var entries: [LaunchdLogEntry] = []
        for (idx, line) in snapshot.stdoutLines.enumerated() {
            entries.append(LaunchdLogEntry(id: "out-\(idx)", stream: .stdout, text: line))
        }
        for (idx, line) in snapshot.stderrLines.enumerated() {
            entries.append(LaunchdLogEntry(id: "err-\(idx)", stream: .stderr, text: line))
        }
        logEntries = entries
    }

    private func appendLiveLogEntries(_ incoming: [LaunchdLogEntry]) {
        guard isLiveStreamingLogs, !incoming.isEmpty else { return }
        for entry in incoming {
            liveLogCounter += 1
            logEntries.append(LaunchdLogEntry(
                id: "live-\(liveLogCounter)-\(entry.id)",
                stream: entry.stream,
                text: entry.text
            ))
        }
        if logEntries.count > 1000 {
            logEntries.removeFirst(logEntries.count - 1000)
        }
    }

    private func scheduleXMLLint(_ xml: String) {
        lintTask?.cancel()
        isValidatingXML = true
        lintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !Task.isCancelled else { return }
            let result = await LaunchdPlistCodec.validateXML(xml)
            guard !Task.isCancelled else { return }
            self.lintResult = result
            self.isValidatingXML = false
        }
    }

    private func scheduleQuickCreateLint(_ xml: String) {
        quickCreateLintTask?.cancel()
        isValidatingQuickCreate = true
        quickCreateLintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !Task.isCancelled else { return }
            let result = await LaunchdPlistCodec.validateXML(xml)
            guard !Task.isCancelled else { return }
            self.quickCreateLintResult = result
            self.isValidatingQuickCreate = false
        }
    }

    private func makeConfirmationIfNeeded(kind: ActionKind, job: LaunchdJob) -> PendingConfirmation? {
        switch kind {
        case .unload:
            return PendingConfirmation(
                job: job,
                kind: kind,
                title: L(hostContext, .confirmUnloadTitle, job.displayName),
                message: L(hostContext, .confirmUnloadMessage, job.label),
                commandPreview: LaunchdCommandBuilder.command(for: .bootout, job: job),
                confirmLabel: L(hostContext, .confirmUnloadButton),
                isDestructive: true
            )
        case .killTerm:
            return PendingConfirmation(
                job: job,
                kind: kind,
                title: L(hostContext, .confirmKillTitle, job.displayName),
                message: L(hostContext, .confirmKillMessage, job.label),
                commandPreview: LaunchdCommandBuilder.command(for: .kill(signal: "SIGTERM"), job: job),
                confirmLabel: L(hostContext, .confirmKillButton),
                isDestructive: true
            )
        case .deletePlist:
            let cmd = "\(LaunchdCommandBuilder.command(for: .bootout, job: job)) && rm \(LaunchdCommandBuilder.shellQuoted(job.plistPath))"
            return PendingConfirmation(
                job: job,
                kind: kind,
                title: L(hostContext, .confirmDeleteTitle, job.displayName),
                message: L(hostContext, .confirmDeleteMessage, job.plistPath),
                commandPreview: cmd,
                confirmLabel: L(hostContext, .confirmDeleteButton),
                isDestructive: true
            )
        case .load, .kickstart, .enable, .disable:
            if job.domain.requiresAdminForLifecycle {
                let launchdAction: LaunchdAction
                switch kind {
                case .load: launchdAction = .bootstrap
                case .kickstart: launchdAction = .kickstart
                case .enable: launchdAction = .enable
                case .disable: launchdAction = .disable
                default: launchdAction = .kickstart
                }
                return PendingConfirmation(
                    job: job,
                    kind: kind,
                    title: L(hostContext, .confirmAdminTitle, job.displayName),
                    message: L(hostContext, .confirmAdminMessage, job.label),
                    commandPreview: LaunchdCommandBuilder.command(for: launchdAction, job: job),
                    confirmLabel: L(hostContext, .confirmAdminButton),
                    isDestructive: false
                )
            }
            return nil
        case .savePlist:
            if job.domain.requiresAdminForPlistWrite {
                return PendingConfirmation(
                    job: job,
                    kind: kind,
                    title: L(hostContext, .confirmAdminTitle, job.displayName),
                    message: L(hostContext, .confirmAdminMessage, job.plistPath),
                    commandPreview: "sudo plutil -lint && install -m 644 \(LaunchdCommandBuilder.shellQuoted(job.plistPath))",
                    confirmLabel: L(hostContext, .confirmAdminButton),
                    isDestructive: false
                )
            }
            return nil
        case .applyFix(let diagnostic):
            if job.domain.requiresAdminForPlistWrite {
                return PendingConfirmation(
                    job: job,
                    kind: kind,
                    title: L(hostContext, .confirmAdminTitle, job.displayName),
                    message: L(hostContext, .confirmAdminMessage, job.label),
                    commandPreview: diagnostic.cliFix ?? LaunchdCommandBuilder.command(for: .kickstart, job: job),
                    confirmLabel: L(hostContext, .confirmAdminButton),
                    isDestructive: false
                )
            }
            return nil
        default:
            return nil
        }
    }

    private func performConfirmedAction(_ kind: ActionKind, for job: LaunchdJob) {
        guard acceptsMutations else { return }
        inFlightJobIDs.insert(job.id)
        beginMutation()

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.inFlightJobIDs.remove(job.id)
                self.endMutation()
            }
            do {
                switch kind {
                case .load:
                    try await self.executor.bootstrap(job)
                    self.hostContext.showToast(.success(L(self.hostContext, .toastBootstrapped, job.displayName)))
                case .unload:
                    try await self.executor.bootout(job)
                    self.hostContext.showToast(.success(L(self.hostContext, .toastBootedOut, job.displayName)))
                case .kickstart:
                    try await self.executor.kickstart(job)
                    self.hostContext.showToast(.success(L(self.hostContext, .toastKickstarted, job.displayName)))
                case .enable:
                    try await self.executor.setEnabled(true, for: job)
                    self.hostContext.showToast(.success(L(self.hostContext, .toastEnabled, job.displayName)))
                case .disable:
                    try await self.executor.setEnabled(false, for: job)
                    self.hostContext.showToast(.success(L(self.hostContext, .toastDisabled, job.displayName)))
                case .killTerm:
                    try await self.executor.kill(job, signal: "SIGTERM")
                    self.hostContext.showToast(.success(L(self.hostContext, .toastSignalSent, job.displayName)))
                case .savePlist(let xml):
                    try await self.executor.savePlistXML(xml, for: job)
                    self.originalPlistXML = xml
                    self.hostContext.showToast(.success(L(self.hostContext, .toastPlistSaved, job.displayName)))
                case .deletePlist:
                    try await self.executor.delete(job)
                    self.pinStore.unpin(job.label)
                    self.hostContext.showToast(.success(L(self.hostContext, .toastJobDeleted, job.displayName)))
                    if case .detail = self.pageMode {
                        self.pageMode = .browse
                    }
                case .applyFix(let diagnostic):
                    try await self.executor.applyFix(diagnostic, for: job)
                    self.hostContext.showToast(.success(L(self.hostContext, .toastFixApplied, job.displayName)))
                default:
                    return
                }
                await self.refresh(force: true)
            } catch {
                self.handleError(error)
            }
        }
    }

    private func handleError(_ error: Error) {
        if let launchdError = error as? LaunchdError {
            switch launchdError {
            case .adminAuthCancelled:
                hostContext.showToast(.info(L(hostContext, .errorAdminCancelled)))
            case .sipProtected(let label):
                hostContext.showToast(.failure(L(hostContext, .errorSipProtected, label)))
            case .invalidPlist(let errors):
                hostContext.showToast(.failure(L(hostContext, .errorInvalidPlist, errors.joined(separator: "; "))))
            case .commandFailed(_, let exitCode, let stderr):
                let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                hostContext.showToast(.failure(L(hostContext, .errorCommandFailed, Int(exitCode), detail)))
            case .fileWriteFailed(let path, let reason):
                hostContext.showToast(.failure(L(hostContext, .errorFileWriteFailed, path, reason)))
            case .unsupportedFix:
                hostContext.showToast(.failure(L(hostContext, .errorUnsupportedFix)))
            }
        } else {
            hostContext.showToast(.failure(error.localizedDescription))
        }
    }

    private func moveJobSelection(delta: Int) {
        let visible = orderedVisibleJobs
        guard !visible.isEmpty else { return }
        if let currentID = selectedJobID,
           let idx = visible.firstIndex(where: { $0.id == currentID }) {
            let next = (idx + delta + visible.count) % visible.count
            selectJob(visible[next], immediate: false)
        } else {
            selectJob(visible[0], immediate: false)
        }
    }

    private func moveActionMenuSelection(delta: Int) {
        let actions = availableQuickActions
        guard !actions.isEmpty else { return }
        actionMenuSelectedIndex = (actionMenuSelectedIndex + delta + actions.count) % actions.count
    }

    private func reconcileSelectionAfterFilterChange() {
        let visible = orderedVisibleJobs
        if let currentID = selectedJobID, visible.contains(where: { $0.id == currentID }) {
            return
        }
        if let first = visible.first {
            selectJob(first, immediate: false)
        } else {
            selectedJobID = nil
        }
    }

    private func findJob(matchingRouteTarget target: String) -> LaunchdJob? {
        if let byID = jobByID(target) {
            return byID
        }
        if let byLabel = jobs.first(where: { $0.label == target }) {
            return byLabel
        }
        return jobs.first(where: { $0.label.caseInsensitiveCompare(target) == .orderedSame })
    }

    private func computeFilteredJobs(
        jobs: [LaunchdJob],
        searchQuery: String,
        activeChip: FilterChip,
        pinnedSet: Set<String>
    ) -> [LaunchdJob] {
        let parsed = parseSearchQuery(searchQuery)
        let hasTokens = !parsed.tokens.isEmpty
        let hasWords = !parsed.words.isEmpty
        if activeChip == .all && !hasTokens && !hasWords {
            return jobs
        }
        return jobs.filter { job in
            if !matchesChip(job, chip: activeChip) {
                return false
            }
            if hasTokens {
                for token in parsed.tokens {
                    if !matchesPrefixToken(job, token: token, pinnedSet: pinnedSet) {
                        return false
                    }
                }
            }
            if hasWords {
                return matchesText(job, words: parsed.words)
            }
            return true
        }
    }

    private func sectionForJob(_ job: LaunchdJob, pinnedSet: Set<String>) -> BrowseSection {
        if !job.domain.isReadOnly && (job.status == .error || !job.diagnostics.isEmpty) {
            return .needsAttention
        }
        if pinnedSet.contains(job.label) {
            return .pinned
        }
        if job.domain.isReadOnly {
            return .appleSystem
        }
        switch job.status {
        case .running: return .running
        case .scheduled, .idle: return .scheduledAndIdle
        case .disabled, .unloaded: return .disabledAndUnloaded
        case .error: return .needsAttention
        }
    }

    private func matchesChip(_ job: LaunchdJob, chip: FilterChip) -> Bool {
        switch chip {
        case .all: return true
        case .broken: return !job.domain.isReadOnly && (job.status == .error || job.diagnostics.contains { $0.severity == .error })
        case .running: return job.status == .running
        case .scheduled: return job.status == .scheduled
        case .userAgents: return job.domain == .userAgent
        case .systemDaemons: return job.domain == .systemDaemon || job.domain == .globalAgent
        }
    }

    private func parseSearchQuery(_ query: String) -> (tokens: [String], words: [String]) {
        guard !query.isEmpty else { return ([], []) }
        let parts = query.split(whereSeparator: \.isWhitespace)
        var tokens: [String] = []
        var words: [String] = []
        for part in parts {
            let lower = part.lowercased()
            if lower.hasPrefix("@") {
                tokens.append(lower)
            } else {
                words.append(lower)
            }
        }
        return (tokens, words)
    }

    private func matchesPrefixToken(_ job: LaunchdJob, token: String, pinnedSet: Set<String>) -> Bool {
        switch token {
        case "@error", "@broken":
            return !job.domain.isReadOnly && (job.status == .error || !job.diagnostics.isEmpty)
        case "@user":
            return job.domain == .userAgent
        case "@daemon":
            return job.domain == .systemDaemon || job.domain == .globalAgent
        case "@sched", "@scheduled":
            return job.status == .scheduled || job.scheduleKind == .calendar || job.scheduleKind == .interval
        case "@apple", "@sip":
            return job.domain == .appleSystem
        case "@pinned", "@pin":
            return pinnedSet.contains(job.label)
        default:
            return true
        }
    }

    private func matchesText(_ job: LaunchdJob, words: [String]) -> Bool {
        let fields = [
            job.displayName.lowercased(),
            job.label.lowercased(),
            job.vendor.lowercased(),
            job.plistPath.lowercased(),
            job.domainTarget.lowercased(),
            job.programArguments.joined(separator: " ").lowercased()
        ]
        for word in words {
            let matched = fields.contains { field in
                field.contains(word) || fuzzySubsequenceMatch(query: word, in: field)
            }
            if !matched { return false }
        }
        return true
    }

    private func fuzzySubsequenceMatch(query: String, in target: String) -> Bool {
        guard query.count >= 2 else { return false }
        var qi = query.startIndex
        var ti = target.startIndex
        while qi < query.endIndex && ti < target.endIndex {
            if query[qi] == target[ti] {
                qi = query.index(after: qi)
            }
            ti = target.index(after: ti)
        }
        return qi == query.endIndex
    }

    private func hasSelectedTextInActiveResponder() -> Bool {
        guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        return textView.selectedRange().length > 0
    }

    private func weekdayName(_ weekday: Int) -> String {
        let symbols = Calendar.current.shortWeekdaySymbols
        let index = weekday % 7
        guard symbols.indices.contains(index) else { return "\(weekday)" }
        return symbols[index]
    }

    private func beginMutation() {
        activeMutationCount += 1
    }

    private func endMutation() {
        activeMutationCount = max(0, activeMutationCount - 1)
        guard activeMutationCount == 0 else { return }
        let waiters = mutationDrainWaiters
        mutationDrainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForMutationsToDrain() async {
        while activeMutationCount > 0 {
            await withCheckedContinuation { continuation in
                mutationDrainWaiters.append(continuation)
            }
        }
    }
}
