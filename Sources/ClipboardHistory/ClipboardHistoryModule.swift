import AppIdentity
import Darwin
import Foundation
import GRDB
import SQLCipher

public actor ClipboardHistoryModule {
    private enum StoreOpenState {
        case unopened
        case opened
        case closed
    }

    /// The encrypted store's own folder, beside `legacyPayloadDirectory`.
    /// A store still found in the legacy folder is moved here on launch.
    public static var defaultStoreRoot: URL {
        applicationDataDirectory.appendingPathComponent("ClipboardHistoryV2")
    }

    /// Where pre-v2 releases keep clipboard payloads, and where the legacy
    /// migration reads them from. It was also the store root for 4.2.0
    /// through 4.2.5, which is how running a pre-v2 release could delete the
    /// store: those releases remove files they do not recognize from this
    /// folder. No v2 file may be created here.
    public static var legacyPayloadDirectory: URL {
        legacyPayloadDirectory(in: applicationDataDirectory)
    }

    /// `legacyPayloadDirectory` inside `applicationDataDirectory` (the
    /// app's `Application Support/dev.bybee.AnyDoor` folder in production),
    /// so the app's migration wiring can run against a temporary folder.
    public static func legacyPayloadDirectory(
        in applicationDataDirectory: URL
    ) -> URL {
        applicationDataDirectory.appendingPathComponent("ClipboardHistory")
    }

    private static var applicationDataDirectory: URL {
        let applicationSupport =
            FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return applicationSupport.appendingPathComponent(AppIdentity.current.bundleIdentifier)
    }

    private var storeOpenState: StoreOpenState
    private var initialDatabasePreparation: (@Sendable (Database) throws -> Void)?
    private var _database: DatabasePool?
    var database: DatabasePool? {
        get {
            ensureOpened()
            return _database
        }
        set {
            _database = newValue
            if newValue != nil {
                storeOpenState = .opened
            }
        }
    }
    var monitoringEnabled = false
    var monitoringRequested = false
    var monitoringConfiguration = ClipboardHistoryMonitoringConfiguration()
    var captureMonitor: ClipboardHistoryCaptureMonitor?
    var isFinalizingClear = false
    /// Advances when a clear applies, so a passive capture that waited for its
    /// write turn can tell that the history it read the pasteboard for has
    /// been cleared since. `isFinalizingClear` already turns away a capture
    /// served while the clear is in flight; this also covers one that actor
    /// scheduling only resumes once the clear has finished.
    var clearEpoch = 0
    /// Advances when a reset replaces the store, so a writer still waiting
    /// for its write turn cannot land in the new store (see
    /// `waitForWriteTurn()`).
    var storeEpoch = 0
    let selfWriteSuppression: ClipboardHistorySelfWriteSuppression
    let monitorInstrumentation: ClipboardHistoryMonitorInstrumentation
    let captureNoticeHandler: ClipboardHistoryCaptureNoticeHandler?
    let notificationCenter: NotificationCenter
    public nonisolated let pasteboardSelfWrites:
        ClipboardHistoryPasteboardSelfWriteFunnel
    let storeRoot: URL
    /// Ordinary editable files are deliberately separate from encrypted storage.
    let syncWorkingRoot: URL
    /// Moves a store out of the pre-v2 folder before every open. Nil only
    /// for test modules that do not model the legacy folder.
    let relocation: ClipboardHistoryStoreRelocation?
    let keyStore: (any ClipboardHistoryMasterKeyStoring)?
    let faultInjector: ClipboardHistoryFaultInjector
    /// The app build failed search index rebuilds are counted against
    /// (`CFBundleVersion` in production): a different build gets the whole
    /// retry budget again (see `searchIndexRebuildFailureLimit`).
    let appBuild: String
    let payloadReclaimer = ClipboardHistoryPayloadReclaimer()
    let now: @Sendable () -> Date
    let maintenanceScheduler:
        (any ClipboardHistoryMaintenanceScheduling)?
    let storageTraversalHook: (@Sendable (URL) throws -> Void)?
    let fingerprintDigest: @Sendable (Data) -> Data
    let duplicateReuseEnabled: Bool
    var legacyDigestReadCount = 0
    var legacyMaximumDigestReadSize = 0
    let visionRecognizer: any ClipboardHistoryVisionRecognizing
    private var _automaticImageTextIndexingEnabled = false
    var automaticImageTextIndexingEnabled: Bool {
        get {
            ensureOpened()
            return _automaticImageTextIndexingEnabled
        }
        set {
            _automaticImageTextIndexingEnabled = newValue
        }
    }
    var derivedJobSchedulerTask: Task<Void, Never>?
    var derivedJobSchedulerToken: UUID?
    var activeDerivedJob: ClipboardHistoryDerivedJobKey?
    nonisolated let derivedJobBootstrap =
        ClipboardHistoryDerivedJobBootstrap()
    private var _searchIndexRebuildTask: Task<SearchIndexRebuildOutcome, Never>?
    var searchIndexRebuildTask: Task<SearchIndexRebuildOutcome, Never>? {
        get {
            ensureOpened()
            return _searchIndexRebuildTask
        }
        set {
            _searchIndexRebuildTask = newValue
        }
    }
    var legacyTagImportTask: Task<ClipboardHistoryLegacyTagImportResult, Error>?
    var workingOutputRecoveryTask: Task<Void, Never>?
    var legacyTagImportStoreTransitions = 0
    private var nextWriteTurn = 0
    private var currentWriteTurn = 0
    private var writeTurnWaiters: [CheckedContinuation<Void, Never>] = []
    var maintenanceTask: Task<Void, Never>?
    nonisolated let maintenanceBootstrap =
        ClipboardHistoryMaintenanceBootstrap()
    var isClosingStore = false
    private var _derivedKeys: ClipboardHistoryDerivedKeys?
    var derivedKeys: ClipboardHistoryDerivedKeys? {
        get {
            ensureOpened()
            return _derivedKeys
        }
        set {
            _derivedKeys = newValue
        }
    }
    private var _availability: ClipboardHistoryStatus.Availability
    var availability: ClipboardHistoryStatus.Availability {
        get {
            ensureOpened()
            return _availability
        }
        set {
            _availability = newValue
        }
    }
    private var _availabilityReason: ClipboardHistoryStatus.AvailabilityReason?
    var availabilityReason: ClipboardHistoryStatus.AvailabilityReason? {
        get {
            ensureOpened()
            return _availabilityReason
        }
        set {
            _availabilityReason = newValue
        }
    }
    var syncServices: ClipboardSyncServices?
    var syncPhase: ClipboardHistorySyncPhase = .disabled
    var deferredSyncFileFailure: ClipboardHistorySyncPhase?
    var syncGeneration: UInt64 = 0
    var activeFileConflictResolutions: Set<UUID> = []
    var syncTask: Task<Void, Never>?
    var syncPollTask: Task<Void, Never>?
    var syncRerunRequested = false
    var syncExplicitRerunRequested = false
    var prioritizedSyncFileDownloads: Set<UUID> = []
    var linkedFileObservers: [UUID: ClipboardLinkedFileObservation] = [:]
    var linkedFileReconciliationTask: Task<Void, Never>?
    let linkedFileMutationGate = ClipboardLinkedFileMutationGate()
    var linkedFileObservationTasks: [UUID: Task<Void, Never>] = [:]
    var linkedFileObservationRevisions: [UUID: UInt64] = [:]
    var linkedFileIdentityEvents: [UUID: ClipboardLinkedFileIdentityEvent] = [:]
    var linkedFileObservationCache: [UUID: ClipboardLinkedObservationCache] = [:]
    var applicationRunningGuards: [UUID: ClipboardApplicationRunningGuard] = [:]
    var activeApplicationUpdates: Set<UUID> = []
    var activeLinkedFilePublications: Set<UUID> = []
    var linkedFilePublicationWaiters: [UUID: [(id: UUID, continuation: CheckedContinuation<Void, Never>)]] = [:]
    var syncSuspended = true
    var syncAccountBindingGeneration: UInt64?

    /// The `appBuild` of a build without a `CFBundleVersion` (`swift run`),
    /// fixed so that relaunching one never resets the retry budget.
    static let unversionedAppBuild = "unversioned"

    /// `captureNotices` receives passive capture notices. It is fixed at
    /// construction so no observed change can precede it.
    public init(
        captureNotices: ClipboardHistoryCaptureNoticeHandler? = nil
    ) {
        let suppression = ClipboardHistorySelfWriteSuppression()
        selfWriteSuppression = suppression
        monitorInstrumentation = ClipboardHistoryMonitorInstrumentation()
        captureNoticeHandler = captureNotices
        notificationCenter = .default
        syncServices = .production()
        pasteboardSelfWrites = ClipboardHistoryPasteboardSelfWriteFunnel(
            suppression: suppression
        )
        let root = Self.defaultStoreRoot
        let acceptanceKeychainPath = ProcessInfo.processInfo.environment[
            "ANYDOOR_CLIPBOARD_HISTORY_ACCEPTANCE_KEYCHAIN_PATH"
        ]
        let keyStore: any ClipboardHistoryMasterKeyStoring = if let acceptanceKeychainPath,
            !acceptanceKeychainPath.isEmpty
        {
            ClipboardHistoryKeychainStore(
                testingKeychainPath: acceptanceKeychainPath,
                allowsInteraction: false
            )
        } else if !AppIdentity.current.usesKeychain {
            ClipboardHistoryFileKeyStore(
                fileURL: Self.applicationDataDirectory.appendingPathComponent(
                    "dev-master-key-v1.bin"
                )
            )
        } else {
            ClipboardHistoryKeychainStore()
        }
        let faultInjector = ClipboardHistoryFaultInjector()
        let appBuild =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
            as? String ?? Self.unversionedAppBuild
        let relocation = ClipboardHistoryStoreRelocation(
            legacyRoot: Self.legacyPayloadDirectory,
            storeRoot: root,
            faultInjector: faultInjector
        )
        storeRoot = root
        syncWorkingRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/AnyDoor/Clipboard", isDirectory: true)
        self.relocation = relocation
        self.keyStore = keyStore
        self.faultInjector = faultInjector
        self.appBuild = appBuild
        now = Date.init
        maintenanceScheduler = SystemClipboardHistoryMaintenanceScheduler()
        storageTraversalHook = nil
        fingerprintDigest = CanonicalIdentity.sha256
        duplicateReuseEnabled = true
        visionRecognizer = ClipboardHistoryVisionRecognizer()
        storeOpenState = .unopened
        initialDatabasePreparation = nil
        _database = nil
        _searchIndexRebuildTask = nil
        _derivedKeys = nil
        _availability = .unavailable
        _availabilityReason = nil
        _automaticImageTextIndexingEnabled = false
    }

    init(
        testingDatabaseURL: URL,
        databaseKey: Data,
        faultInjector: ClipboardHistoryFaultInjector =
            ClipboardHistoryFaultInjector(),
        visionRecognizer: any ClipboardHistoryVisionRecognizing =
            ClipboardHistoryVisionRecognizer(),
        notificationCenter: NotificationCenter = .default,
        appBuild: String = unversionedAppBuild
    ) throws {
        let suppression = ClipboardHistorySelfWriteSuppression()
        selfWriteSuppression = suppression
        monitorInstrumentation = ClipboardHistoryMonitorInstrumentation()
        captureNoticeHandler = nil
        self.notificationCenter = notificationCenter
        pasteboardSelfWrites = ClipboardHistoryPasteboardSelfWriteFunnel(
            suppression: suppression
        )
        storeRoot = testingDatabaseURL.deletingLastPathComponent()
        syncWorkingRoot = testingDatabaseURL.deletingLastPathComponent()
            .appendingPathComponent("Linked Working Copies", isDirectory: true)
        relocation = nil
        keyStore = nil
        self.faultInjector = faultInjector
        self.appBuild = appBuild
        now = Date.init
        maintenanceScheduler = nil
        storageTraversalHook = nil
        fingerprintDigest = CanonicalIdentity.sha256
        duplicateReuseEnabled = true
        self.visionRecognizer = visionRecognizer
        storeOpenState = .opened
        initialDatabasePreparation = nil
        try Self.prepareStoreDirectories(at: storeRoot)
        let openedDatabase = try Self.openDatabase(
            at: testingDatabaseURL,
            databaseKey: databaseKey
        )
        _database = openedDatabase
        _searchIndexRebuildTask = Self.makeSearchIndexRebuildTask(
            for: openedDatabase,
            faultInjector: faultInjector,
            appBuild: appBuild
        )
        let payloadKey =
            ClipboardHistoryKeyDerivation
            .deriveV1(from: databaseKey).payloadKey
        _derivedKeys = ClipboardHistoryDerivedKeys(
            version: 1,
            databaseKey: databaseKey,
            payloadKey: payloadKey
        )
        _availability = .ready
        _availabilityReason = nil
        _automaticImageTextIndexingEnabled = Self
            .storedAutomaticImageTextIndexingSetting(in: openedDatabase)
        derivedJobBootstrap.install(
            Task { [weak self] in
                await self?.startDerivedJobSchedulerIfNeeded()
            }
        )
    }

    /// `legacyStoreRoot` models the pre-v2 folder beside `testingStoreRoot`;
    /// when given, every open first moves a store out of it, as in
    /// production.
    init(
        testingStoreRoot: URL,
        legacyStoreRoot: URL? = nil,
        keyStore: any ClipboardHistoryMasterKeyStoring,
        faultInjector: ClipboardHistoryFaultInjector =
            ClipboardHistoryFaultInjector(),
        now: @escaping @Sendable () -> Date = Date.init,
        maintenanceScheduler:
            (any ClipboardHistoryMaintenanceScheduling)? = nil,
        storageTraversalHook:
            (@Sendable (URL) throws -> Void)? = nil,
        fingerprintDigest: @escaping @Sendable (Data) -> Data =
            CanonicalIdentity.sha256,
        duplicateReuseEnabled: Bool = true,
        visionRecognizer: any ClipboardHistoryVisionRecognizing =
            ClipboardHistoryVisionRecognizer(),
        notificationCenter: NotificationCenter = .default,
        captureNotices: ClipboardHistoryCaptureNoticeHandler? = nil,
        appBuild: String = unversionedAppBuild,
        syncServices: ClipboardSyncServices? = nil,
        testingSyncWorkingRoot: URL? = nil,
        testingDatabasePreparation: (@Sendable (Database) throws -> Void)? = nil
    ) {
        let suppression = ClipboardHistorySelfWriteSuppression()
        selfWriteSuppression = suppression
        monitorInstrumentation = ClipboardHistoryMonitorInstrumentation()
        captureNoticeHandler = captureNotices
        self.notificationCenter = notificationCenter
        pasteboardSelfWrites = ClipboardHistoryPasteboardSelfWriteFunnel(
            suppression: suppression
        )
        let relocation = legacyStoreRoot.map {
            ClipboardHistoryStoreRelocation(
                legacyRoot: $0,
                storeRoot: testingStoreRoot,
                faultInjector: faultInjector
            )
        }
        storeRoot = testingStoreRoot
        syncWorkingRoot = testingSyncWorkingRoot
            ?? testingStoreRoot.appendingPathComponent("Linked Working Copies", isDirectory: true)
        self.relocation = relocation
        self.keyStore = keyStore
        self.faultInjector = faultInjector
        self.appBuild = appBuild
        self.now = now
        self.syncServices = syncServices
        self.maintenanceScheduler = maintenanceScheduler
        self.storageTraversalHook = storageTraversalHook
        self.fingerprintDigest = fingerprintDigest
        self.duplicateReuseEnabled = duplicateReuseEnabled
        self.visionRecognizer = visionRecognizer
        storeOpenState = .unopened
        initialDatabasePreparation = testingDatabasePreparation
        _database = nil
        _searchIndexRebuildTask = nil
        _derivedKeys = nil
        _availability = .unavailable
        _availabilityReason = nil
        _automaticImageTextIndexingEnabled = false
    }

    /// Performs store relocation, Keychain read, SQLCipher open, and integrity
    /// validation lazily on this actor's executor rather than synchronously on
    /// the caller's thread during `init` (which runs on `@MainActor` inside
    /// `AppDelegate.init`). Serialized by actor isolation so concurrent
    /// callers trigger at most one open.
    private func ensureOpened() {
        guard storeOpenState == .unopened else { return }
        storeOpenState = .opened
        guard let keyStore else { return }
        let databasePreparation = initialDatabasePreparation
        initialDatabasePreparation = nil
        let resolution = Self.relocateAndResolveStore(
            relocation: relocation,
            at: storeRoot,
            keyStore: keyStore,
            maintenanceDate: now(),
            databasePreparation: databasePreparation
        )
        _database = resolution.database
        _searchIndexRebuildTask = Self.makeSearchIndexRebuildTask(
            for: resolution.database,
            faultInjector: faultInjector,
            appBuild: appBuild
        )
        _derivedKeys = resolution.keys
        _availability = resolution.availability
        _availabilityReason = resolution.reason
        _automaticImageTextIndexingEnabled = Self
            .storedAutomaticImageTextIndexingSetting(in: resolution.database)
        if resolution.availability == .ready {
            let recoveryTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                try? await self?.recoverWorkingOutputs()
            }
            workingOutputRecoveryTask = recoveryTask
            maintenanceBootstrap.install(
                Task { [weak self] in
                    await withTaskCancellationHandler {
                        await recoveryTask.value
                    } onCancel: {
                        recoveryTask.cancel()
                    }
                    guard !Task.isCancelled else { return }
                    await self?.startMaintenanceTaskIfNeeded()
                }
            )
            derivedJobBootstrap.install(
                Task { [weak self] in
                    guard !Task.isCancelled else { return }
                    await self?.startDerivedJobSchedulerIfNeeded()
                }
            )
        }
    }

    public func setMonitoring(
        _ command: ClipboardHistoryMonitoringCommand,
        configuration: ClipboardHistoryMonitoringConfiguration? = nil
    ) async -> ClipboardHistoryStatus {
        if let configuration {
            monitoringConfiguration = configuration
        }
        if command == .stop, storeOpenState != .opened {
            monitoringRequested = false
            monitoringEnabled = false
            await captureMonitor?.setEnabled(false)
            return ClipboardHistoryStatus(
                availability: _availability,
                reason: _availabilityReason,
                isMonitoring: false,
                searchIndex: nil
            )
        }
        ensureOpened()
        let monitor: ClipboardHistoryCaptureMonitor
        if let captureMonitor {
            monitor = captureMonitor
            await monitor.updateConfiguration(monitoringConfiguration)
        } else {
            monitor = await ClipboardHistoryCaptureMonitor(
                module: self,
                suppression: selfWriteSuppression,
                instrumentation: monitorInstrumentation,
                configuration: monitoringConfiguration,
                isKeychainUnlocked: {
                    ClipboardHistoryKeychainLock.isLoginKeychainUnlocked()
                }
            )
            captureMonitor = monitor
        }

        switch command {
        case .start:
            monitoringRequested = true
            monitoringEnabled = _availability == .ready
            await monitor.setEnabled(
                monitoringEnabled,
                configuration: monitoringConfiguration
            )
        case .stop:
            monitoringRequested = false
            monitoringEnabled = false
            await monitor.setEnabled(false)
        case .migrationStarted:
            monitoringEnabled = false
            await monitor.handleLifecycle(.migrationStarted)
        case .migrationCompleted:
            monitoringEnabled = monitoringRequested && _availability == .ready
            await monitor.handleLifecycle(.migrationCompleted)
            await monitor.setEnabled(
                monitoringEnabled,
                configuration: monitoringConfiguration
            )
        }
        return status()
    }

    public func retry() async {
        guard let keyStore else { return }
        legacyTagImportStoreTransitions += 1
        defer { legacyTagImportStoreTransitions -= 1 }
        if storeOpenState == .unopened {
            storeOpenState = .closed
        }
        await stopLegacyTagImport()
        await suspendSync()
        await stopMaintenanceTask()
        if let recoveryTask = workingOutputRecoveryTask {
            workingOutputRecoveryTask = nil
            recoveryTask.cancel()
            await recoveryTask.value
        }
        await stopDerivedJobScheduler()
        _ = await _searchIndexRebuildTask?.value
        _searchIndexRebuildTask = nil
        if let database = _database {
            try? database.close()
        }
        _database = nil
        storeEpoch += 1
        _derivedKeys = nil
        let resolution = Self.relocateAndResolveStore(
            relocation: relocation,
            at: storeRoot,
            keyStore: keyStore,
            maintenanceDate: now()
        )
        storeOpenState = .opened
        _database = resolution.database
        _searchIndexRebuildTask = Self.makeSearchIndexRebuildTask(
            for: resolution.database,
            faultInjector: faultInjector,
            appBuild: appBuild
        )
        _derivedKeys = resolution.keys
        _availability = resolution.availability
        _availabilityReason = resolution.reason
        _automaticImageTextIndexingEnabled = Self
            .storedAutomaticImageTextIndexingSetting(in: resolution.database)
        if _availability != .ready {
            monitoringEnabled = false
            await captureMonitor?.setEnabled(false)
        } else {
            try? await recoverWorkingOutputs()
            if _availability == .ready, monitoringRequested {
                monitoringEnabled = true
                await captureMonitor?.setEnabled(true)
            }
        }
        startMaintenanceTaskIfNeeded()
        startDerivedJobSchedulerIfNeeded()
    }

    public func status() -> ClipboardHistoryStatus {
        ensureOpened()
        return ClipboardHistoryStatus(
            availability: _availability,
            reason: _availabilityReason,
            isMonitoring: monitoringEnabled,
            searchIndex: currentSearchIndexStatus()
        )
    }

    public func retrySearchIndex() throws
        -> ClipboardHistorySearchIndexStatus
    {
        guard !isClosingStore else {
            throw ClipboardHistoryModuleError.operationUnavailable
        }
        let database = try requiredDatabase()
        let status = try database.read {
            try Self.searchIndexStatus(in: $0)
        }
        guard case .failed = status else {
            return status
        }
        _searchIndexRebuildTask = try Self.retrySearchIndexes(
            in: database,
            faultInjector: faultInjector,
            appBuild: appBuild
        )
        return .indexing
    }

    private func currentSearchIndexStatus()
        -> ClipboardHistorySearchIndexStatus?
    {
        guard _availability == .ready, let database = _database else {
            return nil
        }
        do {
            return try database.read {
                try Self.searchIndexStatus(in: $0)
            }
        } catch {
            return .failed(.stateUnavailable)
        }
    }

    public func monitorMetrics() -> ClipboardHistoryMonitorMetrics {
        monitorInstrumentation.snapshot()
    }

    func publishMutation() {
        notificationCenter.post(
            name: .clipboardHistoryV2DidMutate,
            object: nil
        )
        scheduleSync()
    }

    func installCaptureMonitorForTesting(
        _ monitor: ClipboardHistoryCaptureMonitor
    ) {
        captureMonitor = monitor
    }
}

extension ClipboardHistoryModule {
    /// The live pool, for reads and for code that has already had its write
    /// turn. A synchronous write issued from this actor resolves the pool
    /// through `writableDatabase()` instead, or it parks the actor behind a
    /// search index rebuild.
    func requiredDatabase() throws -> DatabasePool {
        ensureOpened()
        guard _availability == .ready, let database = _database else {
            throw ClipboardHistoryModuleError.storeUnavailable
        }
        return database
    }

    /// The live pool for a write issued from this actor, resolved once the
    /// caller's write turn comes up (see `waitForWriteTurn()`).
    ///
    /// Retry and close can replace or remove the pool while the caller
    /// waits, so it is only looked up afterwards, and any other actor state
    /// read before this call must be read again. A reset meanwhile fails the
    /// call instead.
    func writableDatabase() async throws -> DatabasePool {
        ensureOpened()
        try await waitForWriteTurn()
        return try requiredDatabase()
    }

    /// Whether `waitForWriteTurn()` would suspend right now.
    var mustWaitForWriteTurn: Bool {
        workingOutputRecoveryTask != nil
            || _searchIndexRebuildTask != nil
            || legacyTagImportTask != nil
            || nextWriteTurn != currentWriteTurn
    }

    /// Suspends until no owned legacy import or search index rebuild is in
    /// flight and every earlier writer has had its turn; returns at once otherwise.
    ///
    /// A rebuild holds the pool's writer for one long transaction, about a
    /// minute on a large store. A synchronous `write` issued on this actor
    /// meanwhile parks the actor's thread on the writer queue, and every read
    /// queued behind it (history pages, counts, status) stalls with it.
    /// Waiting here suspends the actor instead, so it keeps serving reads
    /// from the WAL. Turns are served in arrival order, because a finished
    /// task resumes everything awaiting it in no particular order and the
    /// writes queued behind a rebuild would otherwise commit out of order.
    /// A turn covers the caller's code up to its next suspension point; it
    /// does not hold later writers back while an asynchronous write is in
    /// flight.
    ///
    /// Throws `storeUnavailable` when a reset replaced the store while the
    /// caller waited: what it was about to write belongs to the history the
    /// reset discarded, so it must not land in the store that replaced it.
    func waitForWriteTurn() async throws {
        ensureOpened()
        guard mustWaitForWriteTurn else { return }
        let epoch = storeEpoch
        let turn = nextWriteTurn
        nextWriteTurn += 1
        while true {
            if let recovery = workingOutputRecoveryTask {
                await recovery.value
                if workingOutputRecoveryTask == recovery {
                    workingOutputRecoveryTask = nil
                }
            } else if let importing = legacyTagImportTask {
                _ = try? await importing.value
                if legacyTagImportTask == importing { legacyTagImportTask = nil }
            } else if let rebuild = _searchIndexRebuildTask {
                _ = await rebuild.value
                // A retry or reset may have started another one meanwhile.
                if _searchIndexRebuildTask == rebuild {
                    _searchIndexRebuildTask = nil
                }
            } else if currentWriteTurn != turn {
                await withCheckedContinuation { waiter in
                    writeTurnWaiters.append(waiter)
                }
            } else {
                break
            }
        }
        currentWriteTurn += 1
        let waiters = writeTurnWaiters
        writeTurnWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        guard storeEpoch == epoch else {
            throw ClipboardHistoryModuleError.storeUnavailable
        }
    }

    /// Test-only teardown: releases an installed capture monitor, stops
    /// background work, waits for a search index rebuild and closes the pool.
    /// A call before first open marks the module closed without opening the
    /// store. A call after a completed close is a no-op, so a test that closes
    /// mid-test can leave the final close to its teardown. A call while
    /// another close is still running throws `operationUnavailable`.
    func closeStoreForTesting() async throws {
        guard !isClosingStore else {
            throw ClipboardHistoryModuleError.operationUnavailable
        }
        isClosingStore = true
        legacyTagImportStoreTransitions += 1
        defer { legacyTagImportStoreTransitions -= 1 }
        if storeOpenState == .unopened {
            storeOpenState = .closed
        }
        await stopLegacyTagImport()
        await suspendSync()
        // The monitor holds this module strongly. Drop it before the first
        // suspension, so a reentrant caller cannot reuse a monitor that is
        // being torn down. A setMonitoring call during or after the close
        // installs a new monitor that this close does not release, so tests
        // stop their lifecycle before closing the module.
        if let monitor = captureMonitor {
            captureMonitor = nil
            monitoringEnabled = false
            monitoringRequested = false
            await monitor.setEnabled(false)
        }
        await stopMaintenanceTask()
        if let recoveryTask = workingOutputRecoveryTask {
            workingOutputRecoveryTask = nil
            recoveryTask.cancel()
            await recoveryTask.value
        }
        await stopDerivedJobScheduler()
        let rebuildTask = _searchIndexRebuildTask
        if let rebuildTask {
            _ = await rebuildTask.value
        }
        _searchIndexRebuildTask = nil
        do {
            try _database?.close()
            _database = nil
            _derivedKeys = nil
            storeOpenState = .closed
            isClosingStore = false
        } catch {
            isClosingStore = false
            throw error
        }
    }

    func awaitSearchIndexRebuildForTesting() async {
        ensureOpened()
        _ = await _searchIndexRebuildTask?.value
    }

    static func createFoundationStoreForTesting(
        at databaseURL: URL,
        databaseKey: Data
    ) throws {
        let database = try openDatabase(
            at: databaseURL,
            databaseKey: databaseKey,
            migrationTarget: "v1_foundation"
        )
        try database.close()
    }

    func damageSchemaForIntegrityTesting() throws {
        let database = try requiredDatabase()
        try database.writeWithoutTransaction { database in
            try database.execute(sql: "PRAGMA writable_schema = ON")
            try database.execute(
                sql: """
                    UPDATE sqlite_schema
                    SET rootpage = 2147483647
                    WHERE name = 'clipboard_entries'
                    """
            )
            try database.execute(sql: "PRAGMA writable_schema = OFF")
        }
    }

    func damageForeignKeysForIntegrityTesting() throws {
        let database = try requiredDatabase()
        try database.writeWithoutTransaction { database in
            try database.execute(sql: "PRAGMA foreign_keys = OFF")
            try database.execute(
                sql: """
                    INSERT INTO clipboard_entry_tags(entry_id, tag_id)
                    VALUES ('missing-entry', 'integrity-test')
                    """
            )
            try database.execute(sql: "PRAGMA foreign_keys = ON")
        }
    }
}

extension ClipboardHistoryModule {
    struct StoreResolution {
        let database: DatabasePool?
        let keys: ClipboardHistoryDerivedKeys?
        let availability: ClipboardHistoryStatus.Availability
        let reason: ClipboardHistoryStatus.AvailabilityReason?
    }

    enum StoreOpenError: Error, Equatable {
        case authentication
        case corrupt
        case integrity
        case unsupportedSearchIndex
        case io
    }

    static func databaseURL(in root: URL) -> URL {
        root.appendingPathComponent("history.sqlite")
    }

    static func resolveStore(
        at root: URL,
        keyStore: any ClipboardHistoryMasterKeyStoring,
        maintenanceDate: Date,
        databasePreparation: (@Sendable (Database) throws -> Void)? = nil
    ) -> StoreResolution {
        let masterKeyResult = keyStore.load()
        let masterKey: Data
        switch masterKeyResult {
        case .key(let key):
            masterKey = key
        case .missing:
            let databaseURL = databaseURL(in: root)
            let databaseExists = FileManager.default.fileExists(
                atPath: databaseURL.path
            )
            if databaseExists || hasStoreArtifacts(at: root) {
                return unavailable(.missingKey)
            }
            switch keyStore.create() {
            case .key(let key):
                masterKey = key
            case .locked:
                return paused(.keychainLocked)
            case .interactionRequired:
                return unavailable(.keyAccessDenied)
            case .accessDenied:
                return unavailable(.keyAccessDenied)
            case .missing:
                return unavailable(.keychainFailure)
            case .failure:
                return unavailable(.keychainFailure)
            }
        case .locked:
            return paused(.keychainLocked)
        case .interactionRequired:
            return unavailable(.keyAccessDenied)
        case .accessDenied:
            return unavailable(.keyAccessDenied)
        case .failure:
            return unavailable(.keychainFailure)
        }

        return openStore(
            at: root,
            keys: ClipboardHistoryKeyDerivation.deriveV1(from: masterKey),
            maintenanceDate: maintenanceDate,
            databasePreparation: databasePreparation
        )
    }

    /// Opens (or creates) the store at `root` with keys already loaded.
    static func openStore(
        at root: URL,
        keys: ClipboardHistoryDerivedKeys,
        maintenanceDate: Date,
        databasePreparation: (@Sendable (Database) throws -> Void)? = nil
    ) -> StoreResolution {
        do {
            try prepareStoreDirectories(at: root)

            let database = try openDatabase(
                at: databaseURL(in: root),
                databaseKey: keys.databaseKey,
                databasePreparation: databasePreparation
            )
            try database.write { database in
                _ = try ensureMaintenanceDeadline(
                    in: database,
                    at: maintenanceDate
                )
            }
            return StoreResolution(
                database: database,
                keys: keys,
                availability: .ready,
                reason: nil
            )
        } catch StoreOpenError.authentication {
            return unavailable(.databaseAuthenticationFailed)
        } catch StoreOpenError.corrupt {
            return unavailable(.databaseCorrupt)
        } catch StoreOpenError.integrity {
            return unavailable(.databaseIntegrityFailed)
        } catch StoreOpenError.unsupportedSearchIndex {
            return unavailable(.searchIndexUnavailable)
        } catch {
            return unavailable(.storeIOFailure)
        }
    }

    static func unavailable(
        _ reason: ClipboardHistoryStatus.AvailabilityReason
    ) -> StoreResolution {
        StoreResolution(
            database: nil,
            keys: nil,
            availability: .unavailable,
            reason: reason
        )
    }

    static func paused(
        _ reason: ClipboardHistoryStatus.AvailabilityReason
    ) -> StoreResolution {
        StoreResolution(
            database: nil,
            keys: nil,
            availability: .paused,
            reason: reason
        )
    }

    static func openDatabase(
        at databaseURL: URL,
        databaseKey: Data,
        migrationTarget: String? = nil,
        databasePreparation: (@Sendable (Database) throws -> Void)? = nil
    ) throws -> DatabasePool {
        let existed = FileManager.default.fileExists(atPath: databaseURL.path)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.journalMode = .wal
        configuration.busyMode = .immediateError
        configuration.publicStatementArguments = false
        configuration.prepareDatabase { database in
            try database.usePassphrase(databaseKey)
            try database.execute(sql: "PRAGMA cipher_memory_security = ON")
            try database.execute(sql: "PRAGMA secure_delete = ON")
            // Reclaim a previously busy WAL when the next writer resets it.
            try database.execute(sql: "PRAGMA journal_size_limit = 0")
            try databasePreparation?(database)
        }

        do {
            let database = try DatabasePool(
                path: databaseURL.path,
                configuration: configuration
            )
            if existed {
                try validateIntegrity(of: database)
            }
            try validateSearchRuntimeCapabilities(of: database)
            try database.writeWithoutTransaction { database in
                // Replace SQLite's 1,000-frame PASSIVE auto-checkpoint with
                // best-effort truncation, so completed checkpoints do not
                // retain a second disk copy until daily maintenance. The
                // writer's immediate busy policy preserves active readers.
                sqlite3_wal_hook(database.sqliteConnection, { _, connection, schema, frames in
                    if frames >= 1_000 {
                        _ = sqlite3_wal_checkpoint_v2(
                            connection, schema, SQLITE_CHECKPOINT_TRUNCATE,
                            nil, nil
                        )
                    }
                    // The commit already succeeded. A busy reader or a
                    // cleanup failure must not turn it into a failed write.
                    return SQLITE_OK
                }, nil)
                try database.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
                let mode =
                    try Int.fetchOne(
                        database,
                        sql: "PRAGMA auto_vacuum"
                    ) ?? 0
                if mode != 2 {
                    try database.execute(sql: "VACUUM")
                }
            }
            let requiresMigration = try database.read { database in
                try !migrator.hasCompletedMigrations(database)
            }
            if let migrationTarget {
                try migrator.migrate(database, upTo: migrationTarget)
            } else {
                try migrator.migrate(database)
                try prepareSearchIndexState(in: database)
            }
            // Re-validate only when this open actually wrote schema. An
            // already-current store was validated above, and integrity_check
            // reads every page of the (trigram-index-heavy) database — running
            // it twice is the dominant cost of opening a large history.
            if requiresMigration {
                try validateIntegrity(of: database)
            }
            return database
        } catch let error as StoreOpenError {
            throw error
        } catch let error as DatabaseError {
            switch error.resultCode {
            case .SQLITE_NOTADB:
                throw StoreOpenError.authentication
            case .SQLITE_CORRUPT:
                throw StoreOpenError.corrupt
            default:
                throw StoreOpenError.io
            }
        } catch {
            throw StoreOpenError.io
        }
    }

    static func validateIntegrity(of database: DatabasePool) throws {
        try database.read { database in
            let databaseResult = try String.fetchAll(
                database,
                sql: "PRAGMA integrity_check"
            )
            guard databaseResult == ["ok"] else {
                throw StoreOpenError.integrity
            }
            let foreignKeyFailures = try Row.fetchAll(
                database,
                sql: "PRAGMA foreign_key_check"
            )
            guard foreignKeyFailures.isEmpty else {
                throw StoreOpenError.integrity
            }
            let cipherFailures = try String.fetchAll(
                database,
                sql: "PRAGMA cipher_integrity_check"
            )
            guard cipherFailures.isEmpty || cipherFailures == ["ok"] else {
                throw StoreOpenError.integrity
            }
        }
    }

    static func hasStoreArtifacts(at root: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: root.path) else {
            return false
        }
        guard
            let children = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: []
            )
        else {
            return true
        }
        var subdirectoriesToInspect: [URL] = []
        for child in children {
            let name = child.lastPathComponent
            if name == "history.sqlite"
                || name == "history.sqlite-wal"
                || name == "history.sqlite-shm"
            {
                return true
            }
            if name == "payloads" || name == "staging" {
                subdirectoriesToInspect.append(child)
            }
        }
        for directory in subdirectoriesToInspect {
            if directoryContainsAnyEntry(at: directory) {
                return true
            }
        }
        return false
    }

    private static func directoryContainsAnyEntry(at directory: URL) -> Bool {
        guard let stream = opendir(directory.path) else {
            return false
        }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let length = Int(entry.pointee.d_namlen)
            if length == 0 {
                continue
            }
            let isDot = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(
                    to: CChar.self,
                    capacity: length + 1
                ) { name in
                    (length == 1 && name[0] == CChar(UInt8(ascii: ".")))
                        || (length == 2
                            && name[0] == CChar(UInt8(ascii: "."))
                            && name[1] == CChar(UInt8(ascii: ".")))
                }
            }
            if !isDot {
                return true
            }
        }
        return false
    }

    static func prepareStoreDirectories(at root: URL) throws {
        for directory in [
            root,
            root.appendingPathComponent("payloads"),
            root.appendingPathComponent("staging"),
        ] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
        }
    }
}
