import AppKit
import CoreServices
import Foundation
import Observation

@MainActor
@Observable
final class InstalledAppsCatalog {
    static let shared = InstalledAppsCatalog()

    private(set) var apps: [InstalledApp] = []
    private(set) var uninstalledShortcutIDs: Set<UUID> = []
    private(set) var revision: UInt64 = 0
    private(set) var hasCompletedInitialScan: Bool = false

    @ObservationIgnored private var isMonitoring = false
    @ObservationIgnored private var isDirty = true
    @ObservationIgnored private var dirtyGeneration: UInt64 = 0
    @ObservationIgnored private var lastScannedShortcutRecords: [AppShortcutRecord] = []
    @ObservationIgnored private var lastScannedLocaleRevision: UInt64 = .max
    @ObservationIgnored private var inflightScan: Task<Bool, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var streamOwner: AppsFSEventStreamOwner?
    @ObservationIgnored private var workspaceObservers: [WorkspaceObserverToken] = []
    @ObservationIgnored private var localeObservationTask: Task<Void, Never>?

    private static let fsEventQueue = DispatchQueue(label: "dev.bybee.AnyDoor.installed-apps.watcher")
    private static let debounceNanoseconds: UInt64 = 650_000_000

    init() {}

    func startBackgroundMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true
        installFSEventsWatcher()
        installWorkspaceObservers()
        observeLocalizationChanges()
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            _ = await self.performRefresh(priority: .utility)
            let paths = self.apps.map(\.path)
            if !paths.isEmpty {
                AppIconCache.prewarm(paths)
            }
        }
    }

    func refreshIfNeeded() async -> Bool {
        let currentRecords = PanelStore.shared.appShortcutRecords()
        let currentLocaleRev = LocalizationManager.shared.revision
        if hasCompletedInitialScan,
           !isDirty,
           inflightScan == nil,
           lastScannedShortcutRecords == currentRecords,
           lastScannedLocaleRevision == currentLocaleRev {
            return false
        }
        return await performRefresh(priority: .userInitiated)
    }

    func invalidateAndRefresh() async -> Bool {
        isDirty = true
        dirtyGeneration &+= 1
        return await performRefresh(priority: .userInitiated)
    }

    func removeApp(bundleID: String?, path: String) {
        let previousCount = apps.count
        apps.removeAll { $0.path == path }
        var changed = apps.count != previousCount

        let records = PanelStore.shared.appShortcutRecords()
        for record in records {
            let matchesPath = record.path == path
            let matchesBundle = bundleID != nil && record.bundleID == bundleID && !apps.contains { $0.bundleID == record.bundleID }
            if matchesPath || matchesBundle {
                if uninstalledShortcutIDs.insert(record.id).inserted {
                    changed = true
                }
            }
        }

        if changed {
            revision &+= 1
        }
        isDirty = true
        dirtyGeneration &+= 1
    }

    private func performRefresh(priority: TaskPriority) async -> Bool {
        if let existing = inflightScan {
            let startGen = dirtyGeneration
            let result = await existing.value
            if !isDirty,
               dirtyGeneration == startGen,
               lastScannedShortcutRecords == PanelStore.shared.appShortcutRecords(),
               lastScannedLocaleRevision == LocalizationManager.shared.revision {
                return result
            }
        }

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            var anyChanged = false
            while true {
                let capturedGen = self.dirtyGeneration
                let records = PanelStore.shared.appShortcutRecords()
                let localeRev = LocalizationManager.shared.revision
                self.isDirty = false

                let (scannedApps, locations) = await Task.detached(priority: priority) {
                    let apps = InstalledAppsScanner.scan()
                    let locations = InstalledAppsScanner.locateAll(records: records, in: apps)
                    return (apps, locations)
                }.value

                var moves: [UUID: InstalledApp] = [:]
                var uninstalled: Set<UUID> = []
                for (id, location) in locations {
                    switch location {
                    case .unchanged:
                        break
                    case .moved(let app):
                        moves[id] = app
                    case .missing:
                        uninstalled.insert(id)
                    }
                }
                let shortcutsChangedDuringScan = PanelStore.shared.appShortcutRecords() != records
                if !moves.isEmpty {
                    PanelStore.shared.relocateAppShortcuts(moves)
                }

                let previousPaths = Set(self.apps.map(\.path))
                let appsChanged = scannedApps != self.apps
                let uninstalledChanged = uninstalled != self.uninstalledShortcutIDs
                if appsChanged {
                    self.apps = scannedApps
                }
                if uninstalledChanged {
                    self.uninstalledShortcutIDs = uninstalled
                }
                self.hasCompletedInitialScan = true
                if shortcutsChangedDuringScan {
                    self.isDirty = true
                } else {
                    self.lastScannedShortcutRecords = PanelStore.shared.appShortcutRecords()
                }
                self.lastScannedLocaleRevision = localeRev

                if appsChanged || uninstalledChanged {
                    self.revision &+= 1
                    anyChanged = true
                    let addedPaths = scannedApps.map(\.path).filter { !previousPaths.contains($0) }
                    if !addedPaths.isEmpty {
                        AppIconCache.prewarm(addedPaths)
                    }
                }

                if !self.isDirty && self.dirtyGeneration == capturedGen {
                    break
                }
            }
            return anyChanged
        }

        inflightScan = task
        let changed = await task.value
        if inflightScan == task {
            inflightScan = nil
        }
        return changed
    }

    private func scheduleBackgroundRefresh() {
        isDirty = true
        dirtyGeneration &+= 1
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.debounceNanoseconds)
            guard !Task.isCancelled, let self else { return }
            _ = await self.performRefresh(priority: .utility)
        }
    }

    private func installFSEventsWatcher() {
        let box = AppsFSEventCallbackBox { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleBackgroundRefresh()
            }
        }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            Self.fsEventCallback,
            &context,
            InstalledAppsScanner.scanRoots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,
            flags
        ) else {
            return
        }
        FSEventStreamSetDispatchQueue(stream, Self.fsEventQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        streamOwner = AppsFSEventStreamOwner(stream: stream, box: box)
    }

    private func installWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
        ]
        workspaceObservers = names.map { name in
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleBackgroundRefresh()
                }
            }
            return WorkspaceObserverToken(center: center, observer: token)
        }
    }

    private func observeLocalizationChanges() {
        localeObservationTask?.cancel()
        localeObservationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    withObservationTracking {
                        _ = LocalizationManager.shared.revision
                    } onChange: {
                        continuation.resume()
                    }
                }
                guard !Task.isCancelled, let self else { return }
                self.scheduleBackgroundRefresh()
            }
        }
    }

    nonisolated static func shouldTriggerRescan(forPath path: String) -> Bool {
        guard let range = path.range(of: ".app/") else {
            return true
        }
        let remainder = path[range.upperBound...]
        if remainder.isEmpty || remainder == "Contents" || remainder == "Contents/Info.plist" {
            return true
        }
        if remainder.hasPrefix("Contents/Applications") || remainder.hasPrefix("Contents/Developer/Applications") {
            return true
        }
        return false
    }

    private static let fsEventCallback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
        guard let info else { return }
        let paths = (Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as NSArray) as? [String] ?? []
        let urgentMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
        )
        var relevant = false
        for index in 0..<numEvents {
            if (eventFlags[index] & urgentMask) != 0 {
                relevant = true
                break
            }
            if index < paths.count, InstalledAppsCatalog.shouldTriggerRescan(forPath: paths[index]) {
                relevant = true
                break
            }
        }
        guard relevant else { return }
        Unmanaged<AppsFSEventCallbackBox>.fromOpaque(info).takeUnretainedValue().handle()
    }
}

private final class AppsFSEventCallbackBox: @unchecked Sendable {
    private let handler: @Sendable () -> Void
    init(_ handler: @escaping @Sendable () -> Void) { self.handler = handler }
    func handle() { handler() }
}

private final class AppsFSEventStreamOwner: @unchecked Sendable {
    private let stream: FSEventStreamRef
    private let box: AnyObject

    init(stream: FSEventStreamRef, box: AnyObject) {
        self.stream = stream
        self.box = box
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

private final class WorkspaceObserverToken: @unchecked Sendable {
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
