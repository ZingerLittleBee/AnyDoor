import AppKit
import ClipboardHistory
import Foundation
import ImageIO
import Observation

struct ClipboardHistoryPresentationOperations: Sendable {
    let status: @Sendable () async -> ClipboardHistoryStatus
    let page:
        @Sendable (
            ClipboardHistoryQuery,
            ClipboardHistoryCursor?
        ) async throws -> ClipboardHistoryPage
    /// Best-effort total for the same query the pages are drawn from. It shares
    /// the typed filters and the FTS predicate with `page`, so the two agree,
    /// but a failure here must only make the total unavailable — it may never
    /// fail or replace a page that already loaded.
    let count:
        @Sendable (
            ClipboardHistoryQuery
        ) async throws -> Int
    let apply:
        @Sendable (
            ClipboardHistoryMutation
        ) async throws -> ClipboardHistoryMutationOutcome
    let materialize:
        @Sendable (
            ClipboardHistoryMaterializationRequest
        ) async throws -> ClipboardHistoryMaterialization
    let requestSyncFileDownload: @Sendable (ClipboardHistoryEntryID, UUID, UUID) async throws -> Void
    let requestFileConflictDownload: @Sendable (ClipboardHistoryFileConflictPlan, UUID) async throws -> Void
    let resolveFileConflict: @Sendable (ClipboardHistoryFileConflictPlan, ClipboardHistoryFileConflictChoice) async throws -> UUID
    let linkedFileLocations: @Sendable (ClipboardHistoryEntryID) async throws -> [ClipboardHistoryLinkedFileLocation]
    let applicationUpdatePlan: @Sendable (ClipboardHistoryFileLocationSelection) async throws -> ClipboardHistoryApplicationUpdatePlan
    let requestApplicationUpdateDownload: @Sendable (ClipboardHistoryApplicationUpdatePlan) async throws -> Void
    let applyApplicationUpdate: @Sendable (ClipboardHistoryApplicationUpdatePlan) async throws -> Void
    let fileConflictPlan: @Sendable (ClipboardHistoryEntryID, UUID) async throws -> ClipboardHistoryFileConflictPlan
    let retrySyncFileTransfer: @Sendable () async -> Void
    let exportFiles: @Sendable (ClipboardHistoryEntryID, [URL]) async throws -> [URL]
    let associateFileLocation: @Sendable (ClipboardHistoryFileLocationAssociation) async throws -> ClipboardHistoryLinkedFileLocation
    let reassociateFileLocation: @Sendable (ClipboardHistoryFileLocationReassociation) async throws -> ClipboardHistoryLinkedFileLocation
    let setFileLocationPaused: @Sendable (ClipboardHistoryFileLocationSelection, Bool) async throws -> Void
    let tagDefinitions:
        @Sendable () async throws -> [ClipboardHistoryTagDefinition]
    let sourceSummaries:
        @Sendable () async throws -> [ClipboardHistorySourceSummary]
    let createTagDefinition:
        @Sendable (
            String,
            ClipboardHistoryEntryID
        ) async throws -> ClipboardHistoryTagAssignment
    let renameTagDefinition:
        @Sendable (
            String,
            String
        ) async throws -> ClipboardHistoryTagDefinition
    let deleteTagDefinition:
        @Sendable (
            String
        ) async throws -> ClipboardHistoryTagDefinitionUpdate
    let legacyFileRestorePlan:
        @Sendable (
            ClipboardHistoryEntryID
        ) async throws -> ClipboardHistoryLegacyFileRestorePlan
    let restoreLegacyOwnedFiles:
        @Sendable (
            ClipboardHistoryLegacyFileRestoreRequest
        ) async throws -> ClipboardHistoryLegacyFileRestoreOutcome
    /// Starts rebuilding a failed search index. Returns the index's status
    /// afterwards: indexing once a rebuild started, or the current status
    /// when the index had not failed.
    let retrySearchIndex:
        @Sendable () async throws -> ClipboardHistorySearchIndexStatus

    /// - Parameter loadsAggregates: Whether to fetch what only the wall
    ///   shows: the total for the query, the source summaries, and the tag
    ///   definitions. Without them the total stays unknown and the other two
    ///   are empty, so a first page never waits on a history-wide scan whose
    ///   result it would not display.
    init(module: ClipboardHistoryModule, loadsAggregates: Bool = true) {
        status = { await module.status() }
        page = { query, cursor in
            try await module.page(query, after: cursor)
        }
        if loadsAggregates {
            count = { query in
                try await module.count(query)
            }
            tagDefinitions = {
                try await module.tagDefinitions()
            }
            sourceSummaries = {
                try await module.sourceSummaries()
            }
        } else {
            count = { _ in
                throw ClipboardHistoryModuleError.operationUnavailable
            }
            tagDefinitions = { [] }
            sourceSummaries = { [] }
        }
        apply = { mutation in
            try await module.apply(mutation)
        }
        materialize = { request in
            try await module.materialize(request)
        }
        requestSyncFileDownload = { entryID, objectID, versionID in
            try await module.requestSyncFileDownload(entryID: entryID, objectID: objectID, versionID: versionID, waitForSync: false)
        }
        requestFileConflictDownload = { try await module.requestFileConflictDownload($0, versionID: $1) }
        resolveFileConflict = { try await module.resolveFileConflict($0, choosing: $1) }
        fileConflictPlan = { try await module.fileConflictPlan(entryID: $0, objectID: $1) }
        linkedFileLocations = { try await module.linkedFileLocations(for: $0) }
        applicationUpdatePlan = { try await module.applicationUpdatePlan($0) }
        requestApplicationUpdateDownload = { try await module.requestApplicationUpdateDownload($0) }
        applyApplicationUpdate = { try await module.applyApplicationUpdate($0) }
        retrySyncFileTransfer = { await module.retrySync(waitForSync: false) }
        exportFiles = { entryID, destinations in
            try await module.exportFiles(entryID, to: destinations)
        }
        associateFileLocation = { try await module.associateFileLocation($0) }
        reassociateFileLocation = { try await module.reassociateFileLocation($0) }
        setFileLocationPaused = { try await module.setFileLocationPaused($0, paused: $1) }
        createTagDefinition = { name, entryID in
            let assignment = try await module.createTagDefinition(
                named: name,
                assigningTo: entryID
            )
            return assignment
        }
        renameTagDefinition = { id, name in
            let definition = try await module.renameTagDefinition(
                id: id,
                to: name
            )
            return definition
        }
        deleteTagDefinition = { id in
            let update = try await module.deleteTagDefinition(id: id)
            return update
        }
        legacyFileRestorePlan = { entryID in
            try await module.legacyFileRestorePlan(for: entryID)
        }
        restoreLegacyOwnedFiles = { request in
            try await module.restoreLegacyOwnedFiles(request)
        }
        retrySearchIndex = {
            try await module.retrySearchIndex()
        }
    }

    init(
        status: @escaping @Sendable () async -> ClipboardHistoryStatus,
        page:
            @escaping @Sendable (
                ClipboardHistoryQuery,
                ClipboardHistoryCursor?
            ) async throws -> ClipboardHistoryPage,
        count:
            @escaping @Sendable (
                ClipboardHistoryQuery
            ) async throws -> Int = { _ in
                throw ClipboardHistoryModuleError.operationUnavailable
            },
        apply:
            @escaping @Sendable (
                ClipboardHistoryMutation
            ) async throws -> ClipboardHistoryMutationOutcome,
        materialize:
            @escaping @Sendable (
                ClipboardHistoryMaterializationRequest
            ) async throws -> ClipboardHistoryMaterialization,
        tagDefinitions:
            @escaping @Sendable () async throws
                -> [ClipboardHistoryTagDefinition],
        sourceSummaries:
            @escaping @Sendable () async throws
                -> [ClipboardHistorySourceSummary] = { [] },
        createTagDefinition:
            @escaping @Sendable (
                String,
                ClipboardHistoryEntryID
            ) async throws -> ClipboardHistoryTagAssignment = { _, _ in
                throw ClipboardHistoryModuleError.operationUnavailable
            },
        renameTagDefinition:
            @escaping @Sendable (
                String,
                String
            ) async throws -> ClipboardHistoryTagDefinition = { _, _ in
                throw ClipboardHistoryModuleError.operationUnavailable
            },
        deleteTagDefinition:
            @escaping @Sendable (
                String
            ) async throws -> ClipboardHistoryTagDefinitionUpdate = { _ in
                throw ClipboardHistoryModuleError.operationUnavailable
            },
        legacyFileRestorePlan:
            @escaping @Sendable (
                ClipboardHistoryEntryID
            ) async throws -> ClipboardHistoryLegacyFileRestorePlan = { _ in
                throw ClipboardHistoryModuleError.operationUnavailable
            },
        restoreLegacyOwnedFiles:
            @escaping @Sendable (
                ClipboardHistoryLegacyFileRestoreRequest
            ) async throws -> ClipboardHistoryLegacyFileRestoreOutcome = { _ in
                throw ClipboardHistoryModuleError.operationUnavailable
            },
        requestSyncFileDownload: @escaping @Sendable (ClipboardHistoryEntryID, UUID, UUID) async throws -> Void = { _, _, _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        requestFileConflictDownload: @escaping @Sendable (ClipboardHistoryFileConflictPlan, UUID) async throws -> Void = { _, _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        resolveFileConflict: @escaping @Sendable (ClipboardHistoryFileConflictPlan, ClipboardHistoryFileConflictChoice) async throws -> UUID = { _, _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        fileConflictPlan: @escaping @Sendable (ClipboardHistoryEntryID, UUID) async throws -> ClipboardHistoryFileConflictPlan = { _, _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        linkedFileLocations: @escaping @Sendable (ClipboardHistoryEntryID) async throws -> [ClipboardHistoryLinkedFileLocation] = { _ in [] },
        applicationUpdatePlan: @escaping @Sendable (ClipboardHistoryFileLocationSelection) async throws -> ClipboardHistoryApplicationUpdatePlan = { _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        requestApplicationUpdateDownload: @escaping @Sendable (ClipboardHistoryApplicationUpdatePlan) async throws -> Void = { _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        applyApplicationUpdate: @escaping @Sendable (ClipboardHistoryApplicationUpdatePlan) async throws -> Void = { _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        retrySyncFileTransfer: @escaping @Sendable () async -> Void = {},
        exportFiles: @escaping @Sendable (ClipboardHistoryEntryID, [URL]) async throws -> [URL] = { _, _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        associateFileLocation: @escaping @Sendable (ClipboardHistoryFileLocationAssociation) async throws -> ClipboardHistoryLinkedFileLocation = { _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        reassociateFileLocation: @escaping @Sendable (ClipboardHistoryFileLocationReassociation) async throws -> ClipboardHistoryLinkedFileLocation = { _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        setFileLocationPaused: @escaping @Sendable (ClipboardHistoryFileLocationSelection, Bool) async throws -> Void = { _, _ in
            throw ClipboardHistoryModuleError.operationUnavailable
        },
        retrySearchIndex:
            @escaping @Sendable () async throws
                -> ClipboardHistorySearchIndexStatus = {
                    throw ClipboardHistoryModuleError.operationUnavailable
                }
    ) {
        self.status = status
        self.page = page
        self.count = count
        self.apply = apply
        self.materialize = materialize
        self.requestSyncFileDownload = requestSyncFileDownload
        self.requestFileConflictDownload = requestFileConflictDownload
        self.resolveFileConflict = resolveFileConflict
        self.fileConflictPlan = fileConflictPlan
        self.linkedFileLocations = linkedFileLocations
        self.applicationUpdatePlan = applicationUpdatePlan
        self.requestApplicationUpdateDownload = requestApplicationUpdateDownload
        self.applyApplicationUpdate = applyApplicationUpdate
        self.retrySyncFileTransfer = retrySyncFileTransfer
        self.exportFiles = exportFiles
        self.associateFileLocation = associateFileLocation
        self.reassociateFileLocation = reassociateFileLocation
        self.setFileLocationPaused = setFileLocationPaused
        self.tagDefinitions = tagDefinitions
        self.sourceSummaries = sourceSummaries
        self.createTagDefinition = createTagDefinition
        self.renameTagDefinition = renameTagDefinition
        self.deleteTagDefinition = deleteTagDefinition
        self.legacyFileRestorePlan = legacyFileRestorePlan
        self.restoreLegacyOwnedFiles = restoreLegacyOwnedFiles
        self.retrySearchIndex = retrySearchIndex
    }
}

/// The single UI-facing signal about the tail of the loaded prefix.
///
/// It deliberately hides the opaque cursor, the single-flight latch and the
/// rebase machinery: a paging surface only needs to know whether there is more
/// history behind the last loaded entry, whether a fetch is in flight, and
/// whether the last attempt failed and can be retried.
enum ClipboardHistoryPagingState: Equatable {
    /// The loaded prefix reaches the end of the result set.
    case complete
    /// More history exists behind the last loaded entry.
    case moreAvailable
    /// A page (or a rebase chain) is being fetched. Loaded entries stay visible.
    case loading
    /// The last attempt failed. Loaded entries and the cursor are retained, so
    /// a later `loadNextPage()` retries from the same position.
    case failed
}

enum ClipboardHistoryContentState: Equatable {
    case loading
    case content
    case empty
    case indexing
    /// The store is fine, but its search index failed, so a query cannot
    /// run. Browsing without one still works.
    case searchUnavailable(ClipboardHistorySearchIndexFailure)
    case unavailable(ClipboardHistoryStatus.AvailabilityReason?)
}

struct ClipboardHistoryPresentationSource: Equatable, Identifiable {
    let id: ClipboardHistorySourceID
    let bundleID: String?
    let name: String
    let count: Int
}

enum ClipboardHistoryActionFailure: Equatable {
    case previewChanged
    case operationUnavailable
    case entryNotFound
    case storeUnavailable
    case storageFailure
    case payloadAuthenticationFailed
    case payloadUnavailable
    case fileReferencesUnavailable(
        entryID: ClipboardHistoryEntryID,
        count: Int
    )
    case syncFilesPending(entryID: ClipboardHistoryEntryID, count: Int)
    case fileExportCollision
    case invalidFileAssociation
    case fileLocationAlreadyAssociated
    case fileCollectionRequiresRestore(
        entryID: ClipboardHistoryEntryID,
        ownedCount: Int,
        unavailableCount: Int
    )
    case invalidTagIDs
    case invalidTagDefinition
    case invalidTextEdit
    case unknown

    init(_ error: any Error) {
        guard let moduleError = error as? ClipboardHistoryModuleError else {
            self = .unknown
            return
        }
        switch moduleError {
        case .operationUnavailable:
            self = .operationUnavailable
        case .entryNotFound:
            self = .entryNotFound
        case .storeUnavailable:
            self = .storeUnavailable
        case .storageFailure:
            self = .storageFailure
        case .payloadAuthenticationFailed:
            self = .payloadAuthenticationFailed
        case .payloadUnavailable:
            self = .payloadUnavailable
        case .fileReferencesUnavailable(let entryID, let count):
            self = .fileReferencesUnavailable(
                entryID: entryID,
                count: count
            )
        case .syncFilesPending(let entryID, let count):
            self = .syncFilesPending(entryID: entryID, count: count)
        case .fileExportCollision:
            self = .fileExportCollision
        case .invalidFileAssociation:
            self = .invalidFileAssociation
        case .fileLocationAlreadyAssociated:
            self = .fileLocationAlreadyAssociated
        case .fileCollectionRequiresRestore(
            let entryID,
            let ownedCount,
            let unavailableCount
        ):
            self = .fileCollectionRequiresRestore(
                entryID: entryID,
                ownedCount: ownedCount,
                unavailableCount: unavailableCount
            )
        case .invalidTagIDs:
            self = .invalidTagIDs
        case .invalidTagName,
             .duplicateTagName,
             .tagDefinitionNotFound:
            self = .invalidTagDefinition
        case .invalidTextEdit:
            self = .invalidTextEdit
        case .resetFailed,
             .invalidFileExport,
             .invalidConfirmation,
             .unsupportedLegacyTransferVersion,
             .legacyMigrationFailed,
             .legacyMigrationStoreNotEmpty,
             .invalidLegacyFileRestore,
             .legacyFileRestoreCollision,
             .legacyFileRestoreFailed,
             .legacyCleanupFailed:
            self = .unknown
        }
    }
}

enum ClipboardApplicationUpdateNotice: Equatable {
    case applied, changed, unavailable, applyFailed, downloadPending, downloadFailed
    case blocked(ClipboardHistoryApplicationUpdateState)
}

enum ClipboardFileConflictNotice: Equatable {
    case changed, unavailable, resolutionFailed, submitted, downloadPending, downloadFailed
}

@MainActor
@Observable
final class ClipboardHistoryPresentationModel {
    /// How close to the tail a visible entry has to be for the legacy
    /// `prefetchIfNeeded(visibleID:)` wrapper to ask for the next page. Only
    /// that wrapper uses it; a paging sentinel calls `loadNextPage()` directly.
    private static let prefetchDistance = 6
    /// A rebase may never turn into an unbounded chase of a store that keeps
    /// growing under it, so its continuation fetches are capped even if the
    /// derived budget would allow more.
    private static let rebasePageBudgetLimit = 64
    /// How many times a rebase may start over because a *second* `.restarted`
    /// page arrived while it was rebuilding. A further restart aborts instead,
    /// which is what stops a busy store from live-locking the paging tail.
    private static let rebaseRestartAllowance = 1
    /// A materialization holds the decrypted payload — for an image entry that
    /// is the whole bitmap. Paging is unbounded, so the cache has to be bounded
    /// explicitly or scrolling a long history with previews open grows the
    /// resident set without limit.
    private static let materializationCacheLimit = 16

    /// Cost limit for decoded thumbnail `NSImage` instances (bytes of decoded
    /// RGBA pixels). Keeps scrolling & selection redraws O(1) without letting
    /// resident bitmap memory grow unbounded across long histories.
    private nonisolated static let decodedPreviewCacheCostLimit = 32 * 1024 * 1024

    /// Carries a freshly decoded `NSImage` from a detached ImageIO task back
    /// to `@MainActor`. Sound because the image is never mutated after decode.
    private struct SendablePreviewImage: @unchecked Sendable {
        let image: NSImage
        let cost: Int
    }

    private let operations: ClipboardHistoryPresentationOperations
    @ObservationIgnored private var nextCursor: ClipboardHistoryCursor?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var isLoadingMore = false
    @ObservationIgnored private var isRefreshingForStoreChange = false
    /// A store change arrived while a refresh was already running, or while
    /// paging held the prefix; the refresh runs (again) once that settles.
    @ObservationIgnored private var storeChangePending = false
    @ObservationIgnored private var firstPageTask: Task<FirstPageResult, any Error>?
    @ObservationIgnored private var pagingTask: Task<ClipboardHistoryPage, any Error>?
    @ObservationIgnored private var materializationCache:
        [MaterializationKey: ClipboardHistoryMaterialization] = [:]
    /// Least-recently-used first. Kept in step with `materializationCache` by
    /// `cacheMaterialization` / `pruneMaterializations`.
    @ObservationIgnored private var materializationOrder: [MaterializationKey] = []
    private(set) var materializationGeneration: UInt64 = 0
    /// Bumped only when a currently listed entry's materialization is
    /// invalidated in place, so pruning stale or unlisted generation keys
    /// never triggers SwiftUI redraws.
    private var entryInvalidationTick: UInt64 = 0
    @ObservationIgnored private var entryMaterializationGenerations: [ClipboardHistoryEntryID: UInt64] = [:]
    @ObservationIgnored private var inFlightMaterializationCounts: [ClipboardHistoryEntryID: Int] = [:]
    @ObservationIgnored private var unlistedMaterializationGeneration: UInt64 = 0
    /// Whether an entry's materialization had exact text on every item, which
    /// is what the ⌥↵ hint offers. Kept `@ObservationIgnored` apart from the
    /// bounded cache so loading any non-selected card never invalidates the
    /// wall; `selectedSupportsPlainTextPaste` exposes only the selected
    /// entry's status to SwiftUI. Cleared with the cache on an edit, a delete,
    /// a restore and a page pruning; a favorite or a tag leaves the payload
    /// alone and keeps it.
    @ObservationIgnored private var plainTextEligibility: [ClipboardHistoryEntryID: Bool] = [:]
    /// O(1) index map mirroring `entries`. Always kept in sync by `setEntries`,
    /// `appendPage`, and `apply(.delete)`.
    @ObservationIgnored private var entryIndexByID: [ClipboardHistoryEntryID: Int] = [:]
    @ObservationIgnored private let decodedPreviewCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = ClipboardHistoryPresentationModel.decodedPreviewCacheCostLimit
        return cache
    }()
    @ObservationIgnored private var decodedPreviewInflight: [String: Task<SendablePreviewImage?, Never>] = [:]
    private(set) var entries: [ClipboardHistoryEntry] = []
    private(set) var query = ClipboardHistoryQuery()
    private(set) var selectedID: ClipboardHistoryEntryID?
    /// Targeted observable flag for the wall's ⌥↵ plain-text hint so card
    /// loads never trigger full-wall redraws.
    private(set) var selectedSupportsPlainTextPaste = false
    private(set) var contentState: ClipboardHistoryContentState = .loading
    private(set) var applicationUpdatePlan: ClipboardHistoryApplicationUpdatePlan?
    private(set) var applicationUpdateNotice: ClipboardApplicationUpdateNotice?
    private(set) var applicationUpdateSelection: ClipboardHistoryFileLocationSelection?
    private(set) var isPerformingApplicationUpdateAction = false
    @ObservationIgnored private var applicationUpdateGeneration = 0
    var hasFileActionSheet: Bool { applicationUpdateSelection != nil || fileConflictEntryID != nil }
    private(set) var fileConflictNotice: ClipboardFileConflictNotice?
    private(set) var fileConflictEntryID: ClipboardHistoryEntryID?
    private(set) var fileConflictPlan: ClipboardHistoryFileConflictPlan?
    private(set) var isPerformingFileConflictAction = false
    @ObservationIgnored private var fileConflictObjectID: UUID?
    @ObservationIgnored private var fileConflictGeneration = 0
    private(set) var actionFailure: ClipboardHistoryActionFailure?
    private(set) var tags: [ClipboardHistoryTagDefinition] = []
    private(set) var sources: [ClipboardHistoryPresentationSource] = []
    private(set) var pagingState: ClipboardHistoryPagingState = .complete
    /// How many entries satisfy `query` in total, or `nil` while that is
    /// unknown. It is refreshed whenever a new generation of the prefix is
    /// published; a failed count only clears it and never disturbs the entries.
    private(set) var totalCount: Int?
    /// True while `retrySearchIndex()` is starting a rebuild and reloading.
    private(set) var isRetryingSearchIndex = false

    /// O(1) position of `selectedID` in `entries`. Reads `entries` so SwiftUI
    /// observation tracks prepends/deletes that shift the selected card's
    /// position even when `selectedID` itself stays unchanged.
    var selectedIndex: Int? {
        guard let selectedID else { return nil }
        let currentEntries = entries
        guard let index = entryIndexByID[selectedID],
            currentEntries.indices.contains(index)
        else {
            return nil
        }
        return index
    }

    var selectedEntry: ClipboardHistoryEntry? {
        guard let selectedID else { return nil }
        return entry(for: selectedID)
    }

    func entryIndex(for id: ClipboardHistoryEntryID) -> Int? {
        let currentEntries = entries
        guard let index = entryIndexByID[id],
            currentEntries.indices.contains(index)
        else {
            return nil
        }
        return index
    }

    func entry(for id: ClipboardHistoryEntryID) -> ClipboardHistoryEntry? {
        let currentEntries = entries
        guard let index = entryIndexByID[id],
            currentEntries.indices.contains(index)
        else {
            return nil
        }
        return currentEntries[index]
    }

    /// Exposed for performance/leak regression tests.
    var trackedEntryGenerationCountForTesting: Int {
        entryMaterializationGenerations.count
    }

    /// `loadsAggregates` is forwarded to
    /// `ClipboardHistoryPresentationOperations.init(module:loadsAggregates:)`.
    init(module: ClipboardHistoryModule, loadsAggregates: Bool = true) {
        operations = ClipboardHistoryPresentationOperations(
            module: module,
            loadsAggregates: loadsAggregates
        )
    }

    init(operations: ClipboardHistoryPresentationOperations) {
        self.operations = operations
    }

    func materializationIdentity(for entry: ClipboardHistoryEntry) -> String {
        _ = entryInvalidationTick
        return entry.filePresentationIdentity + ":" + String(entry.materializationRevision)
            + ":" + String(materializationGeneration)
            + ":" + String(entryMaterializationGenerations[entry.id, default: 0])
    }

    /// O(1) synchronous cache lookup for an already-decoded preview image.
    /// Never decodes PNG bytes on the main thread.
    func cachedPreviewImage(forIdentity identity: String) -> NSImage? {
        decodedPreviewCache.object(forKey: identity as NSString)
    }

    /// Decodes a preview PNG off the main actor via ImageIO (forcing immediate
    /// decompression off-main) and caches it by `identity` in `decodedPreviewCache`.
    func decodedPreviewImage(
        from data: Data,
        forIdentity identity: String
    ) async -> NSImage? {
        if let cached = decodedPreviewCache.object(forKey: identity as NSString) {
            return cached
        }
        let task: Task<SendablePreviewImage?, Never>
        if let existing = decodedPreviewInflight[identity] {
            task = existing
        } else {
            task = Task.detached(priority: .userInitiated) {
                Self.decodePreviewImage(from: data)
            }
            decodedPreviewInflight[identity] = task
        }
        let decoded = await task.value
        if decodedPreviewInflight[identity] == task {
            decodedPreviewInflight.removeValue(forKey: identity)
        }
        if let decoded {
            decodedPreviewCache.setObject(
                decoded.image,
                forKey: identity as NSString,
                cost: decoded.cost
            )
        }
        return decoded?.image
    }

    private nonisolated static func decodePreviewImage(
        from data: Data
    ) -> SendablePreviewImage? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
            let cgImage = CGImageSourceCreateImageAtIndex(
                source,
                0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            )
        {
            return SendablePreviewImage(
                image: NSImage(cgImage: cgImage, size: .zero),
                cost: cgImage.height * cgImage.bytesPerRow
            )
        }
        guard let fallback = NSImage(data: data) else { return nil }
        return SendablePreviewImage(image: fallback, cost: data.count)
    }

    func reload() async {
        invalidateAllMaterializations()
        await loadFirstPage(preservingSelection: true)
    }

    /// Brings a presented list up to date after the store announced a change
    /// (`clipboardHistoryV2DidMutate`) — above all a capture that committed
    /// after the list loaded. A copied image is read, canonicalized, and
    /// published well after the copy itself, so a wall opened right after
    /// copying it would otherwise keep showing history without it until it
    /// was closed and opened again.
    ///
    /// The loaded prefix is rebuilt to the depth already on screen and
    /// published in one step, keeping the selection by id. Changes that land
    /// while a refresh runs coalesce into one more pass.
    func refreshForStoreChange() async {
        invalidateUnlistedMaterializations()
        guard !isRefreshingForStoreChange else {
            storeChangePending = true
            return
        }
        isRefreshingForStoreChange = true
        defer { isRefreshingForStoreChange = false }
        repeat {
            storeChangePending = false
            await refreshLoadedPrefix()
        } while storeChangePending && !isLoadingMore
    }

    private func refreshLoadedPrefix() async {
        // A first load in flight may have read the store before the change
        // committed, and with nothing on screen there is nothing to keep, so a
        // fresh first page is the whole refresh.
        guard firstPageTask == nil, contentState == .content else {
            await loadFirstPage(preservingSelection: true)
            return
        }
        // Paging owns the prefix and its cursor until it settles; it picks
        // this refresh up when it does.
        guard !isLoadingMore else {
            storeChangePending = true
            return
        }
        let requestRevision = revision
        let requestQuery = query
        isLoadingMore = true
        defer {
            if requestRevision == revision {
                isLoadingMore = false
                pagingTask = nil
            }
        }
        let head: ClipboardHistoryPage
        do {
            head = try await fetchPage(query: requestQuery, cursor: nil)
        } catch {
            // A background refresh never disturbs what is on screen; the next
            // change or the next open tries again.
            return
        }
        guard requestRevision == revision, requestQuery == query,
            case .ready = head.state
        else {
            return
        }
        // The loaded depth, not one page more like paging asks for, so a run
        // of captures does not grow the prefix each time. New entries push as
        // many off the loaded tail; a selection in the last page walks one
        // page further so it is never pushed off and replaced.
        let selectionIsInLastPage = selectedID.flatMap { id in
            entryIndexByID[id]
        }.map { $0 >= entries.count - head.entries.count } ?? false
        let pagingStateBefore = pagingState
        await rebase(
            onto: head,
            requestRevision: requestRevision,
            requestQuery: requestQuery,
            targetDepth: selectionIsInLastPage
                ? entries.count
                : max(0, entries.count - 1)
        )
        // A rebase that could not publish keeps the old prefix and reports a
        // paging failure for the user to retry. Nobody asked this refresh to
        // page, so the tail keeps the state it had.
        if requestRevision == revision, pagingState == .failed {
            pagingState = pagingStateBefore
        }
    }

    func setQuery(_ query: ClipboardHistoryQuery) async {
        guard query != self.query else { return }
        self.query = query
        await loadFirstPage(preservingSelection: true)
    }

    func legacyFileRestorePlan(
        for entryID: ClipboardHistoryEntryID
    ) async -> ClipboardHistoryLegacyFileRestorePlan? {
        actionFailure = nil
        do {
            return try await operations.legacyFileRestorePlan(entryID)
        } catch {
            actionFailure = ClipboardHistoryActionFailure(error)
            return nil
        }
    }

    func restoreLegacyOwnedFiles(
        _ request: ClipboardHistoryLegacyFileRestoreRequest
    ) async -> Bool {
        actionFailure = nil
        do {
            _ = try await operations.restoreLegacyOwnedFiles(request)
            invalidateMaterializations(for: request.entryID)
            return true
        } catch {
            actionFailure = ClipboardHistoryActionFailure(error)
            return false
        }
    }

    func beginApplicationUpdate(_ selection: ClipboardHistoryFileLocationSelection) async {
        dismissFileConflict()
        dismissApplicationUpdate()
        applicationUpdateSelection = selection
        await refreshApplicationUpdate()
    }

    func refreshApplicationUpdate() async {
        guard !isPerformingApplicationUpdateAction, applicationUpdateNotice != .applied else { return }
        let generation = applicationUpdateGeneration
        isPerformingApplicationUpdateAction = true
        applicationUpdateNotice = nil
        await loadApplicationUpdate(generation: generation)
        guard generation == applicationUpdateGeneration else { return }
        isPerformingApplicationUpdateAction = false
    }

    private func loadApplicationUpdate(generation: Int) async {
        guard let selection = applicationUpdateSelection else { return }
        do {
            var current = try await currentApplicationUpdateSelection(selection)
            var remainingRetries = 4
            while generation == applicationUpdateGeneration {
                do {
                    let plan = try await operations.applicationUpdatePlan(current)
                    guard generation == applicationUpdateGeneration else { return }
                    applicationUpdateSelection = current
                    applicationUpdatePlan = plan
                    return
                } catch {
                    let refreshed = try await currentApplicationUpdateSelection(selection)
                    guard remainingRetries > 0, refreshed.expectedRevision != current.expectedRevision else { throw error }
                    remainingRetries -= 1
                    current = refreshed
                }
            }
        } catch {
            guard generation == applicationUpdateGeneration else { return }
            applicationUpdatePlan = nil
            applicationUpdateNotice = .unavailable
        }
    }

    private func currentApplicationUpdateSelection(
        _ selection: ClipboardHistoryFileLocationSelection
    ) async throws -> ClipboardHistoryFileLocationSelection {
        let locations = try await operations.linkedFileLocations(selection.entryID)
        guard let location = locations.first(where: { $0.id == selection.locationID }) else {
            throw ClipboardHistoryApplicationUpdateError.stalePlan
        }
        return ClipboardHistoryFileLocationSelection(entryID: selection.entryID,
            locationID: location.id, expectedRevision: location.revision)
    }

    func dismissApplicationUpdate() {
        applicationUpdateGeneration += 1
        applicationUpdatePlan = nil
        applicationUpdateNotice = nil
        applicationUpdateSelection = nil
        isPerformingApplicationUpdateAction = false
    }

    func downloadApplicationUpdate() async {
        guard !isPerformingApplicationUpdateAction, let plan = applicationUpdatePlan,
              plan.state == .requiresDownload else { return }
        let generation = applicationUpdateGeneration
        isPerformingApplicationUpdateAction = true
        applicationUpdateNotice = nil
        do {
            try await operations.requestApplicationUpdateDownload(plan)
            guard generation == applicationUpdateGeneration else { return }
            await loadApplicationUpdate(generation: generation)
            guard generation == applicationUpdateGeneration else { return }
            if applicationUpdatePlan?.state == .requiresDownload { applicationUpdateNotice = .downloadPending }
        } catch {
            guard generation == applicationUpdateGeneration else { return }
            await loadApplicationUpdate(generation: generation)
            guard generation == applicationUpdateGeneration else { return }
            if applicationUpdatePlan != nil {
                applicationUpdateNotice = (error as? ClipboardHistoryApplicationUpdateError) == .stalePlan
                    || (error as? ClipboardHistoryModuleError) == .operationUnavailable ? .changed : .downloadFailed
            }
        }
        isPerformingApplicationUpdateAction = false
    }

    func applyApplicationUpdate() async {
        guard !isPerformingApplicationUpdateAction, let plan = applicationUpdatePlan, plan.state == .ready else { return }
        let generation = applicationUpdateGeneration
        isPerformingApplicationUpdateAction = true
        applicationUpdateNotice = nil
        do {
            try await operations.applyApplicationUpdate(plan)
            guard generation == applicationUpdateGeneration else { return }
            applicationUpdatePlan = nil
            applicationUpdateNotice = .applied
            invalidateMaterializations(for: plan.entryID)
            await refreshForStoreChange()
        } catch {
            guard generation == applicationUpdateGeneration else { return }
            await loadApplicationUpdate(generation: generation)
            guard generation == applicationUpdateGeneration else { return }
            if applicationUpdatePlan != nil {
                switch error as? ClipboardHistoryApplicationUpdateError {
                case .stalePlan: applicationUpdateNotice = .changed
                case .running: applicationUpdateNotice = .blocked(.running)
                case .identityUncertain: applicationUpdateNotice = .blocked(.identityUncertain)
                case .localChanges: applicationUpdateNotice = .blocked(.localChanges)
                case nil where (error as? ClipboardHistoryModuleError) == .operationUnavailable:
                    applicationUpdateNotice = .changed
                default: applicationUpdateNotice = .applyFailed
                }
            }
        }
        guard generation == applicationUpdateGeneration else { return }
        isPerformingApplicationUpdateAction = false
    }

    func beginFileConflict(entryID: ClipboardHistoryEntryID, objectID: UUID) async {
        dismissApplicationUpdate()
        dismissFileConflict()
        fileConflictEntryID = entryID
        fileConflictObjectID = objectID
        await refreshFileConflict()
    }

    func dismissFileConflict() {
        fileConflictGeneration += 1
        fileConflictEntryID = nil
        fileConflictObjectID = nil
        fileConflictPlan = nil
        fileConflictNotice = nil
        isPerformingFileConflictAction = false
    }

    func refreshFileConflict() async {
        guard !isPerformingFileConflictAction, fileConflictNotice != .submitted else { return }
        let generation = fileConflictGeneration
        isPerformingFileConflictAction = true
        fileConflictNotice = nil
        await loadFileConflict(generation: generation)
        guard fileConflictGeneration == generation else { return }
        isPerformingFileConflictAction = false
    }

    func resolveFileConflict(choosing choice: ClipboardHistoryFileConflictChoice) async {
        guard !isPerformingFileConflictAction, let plan = fileConflictPlan,
              plan.ancestryComplete,
              plan.candidates.contains(where: { $0.id == choice && $0.availability == .available }) else { return }
        let generation = fileConflictGeneration
        isPerformingFileConflictAction = true
        fileConflictNotice = nil
        do {
            _ = try await operations.resolveFileConflict(plan, choice)
            guard fileConflictGeneration == generation else { return }
            fileConflictPlan = nil
            fileConflictNotice = .submitted
            invalidateMaterializations(for: plan.entryID)
        } catch {
            guard fileConflictGeneration == generation else { return }
            await loadFileConflict(generation: generation)
            guard fileConflictGeneration == generation else { return }
            if fileConflictPlan != nil {
                fileConflictNotice = (error as? ClipboardHistoryFileConflictError) == .stalePlan ? .changed : .resolutionFailed
            }
        }
        isPerformingFileConflictAction = false
    }

    func downloadFileConflictVersion(_ versionID: UUID) async {
        guard !isPerformingFileConflictAction, let plan = fileConflictPlan,
              plan.candidates.contains(where: { $0.id == .version(versionID) && $0.availability == .requiresDownload }) else { return }
        let generation = fileConflictGeneration
        isPerformingFileConflictAction = true
        fileConflictNotice = nil
        do {
            try await operations.requestFileConflictDownload(plan, versionID)
            guard fileConflictGeneration == generation else { return }
            await loadFileConflict(generation: generation)
            guard fileConflictGeneration == generation else { return }
            if let candidate = fileConflictPlan?.candidates.first(where: { $0.id == .version(versionID) }),
               candidate.availability != .available {
                fileConflictNotice = .downloadPending
            }
        } catch {
            guard fileConflictGeneration == generation else { return }
            await loadFileConflict(generation: generation)
            guard fileConflictGeneration == generation else { return }
            if fileConflictPlan != nil {
                fileConflictNotice = (error as? ClipboardHistoryFileConflictError) == .stalePlan ? .changed : .downloadFailed
            }
        }
        isPerformingFileConflictAction = false
    }

    private func loadFileConflict(generation: Int) async {
        guard let entryID = fileConflictEntryID, let objectID = fileConflictObjectID else { return }
        do {
            let plan = try await operations.fileConflictPlan(entryID, objectID)
            guard fileConflictGeneration == generation else { return }
            fileConflictPlan = plan
        } catch {
            guard fileConflictGeneration == generation else { return }
            fileConflictPlan = nil
            fileConflictNotice = .unavailable
        }
    }

    @discardableResult
    func transferSyncFile(_ file: ClipboardHistorySyncFileSummary, entryID: ClipboardHistoryEntryID) async -> ClipboardHistoryActionFailure? {
        actionFailure = nil
        do {
            if file.uploadPending {
                await operations.retrySyncFileTransfer()
            } else {
                try await operations.requestSyncFileDownload(entryID, file.id, file.versionID)
            }
            invalidateMaterializations(for: entryID)
            return nil
        } catch {
            let failure = ClipboardHistoryActionFailure(error)
            actionFailure = failure
            return failure
        }
    }

    func exportFiles(_ entryID: ClipboardHistoryEntryID, to destinations: [URL]) async -> Bool {
        actionFailure = nil
        do {
            _ = try await operations.exportFiles(entryID, destinations)
            return true
        } catch {
            actionFailure = ClipboardHistoryActionFailure(error)
            return false
        }
    }

    func associateFileLocation(_ request: ClipboardHistoryFileLocationAssociation) async -> Bool {
        actionFailure = nil
        do {
            _ = try await operations.associateFileLocation(request)
            invalidateMaterializations(for: request.entryID)
            await refreshForStoreChange()
            return true
        } catch {
            actionFailure = ClipboardHistoryActionFailure(error)
            return false
        }
    }

    func reassociateFileLocation(_ request: ClipboardHistoryFileLocationReassociation) async -> Bool {
        actionFailure = nil
        do {
            _ = try await operations.reassociateFileLocation(request)
            invalidateMaterializations(for: request.selection.entryID)
            await refreshForStoreChange()
            return true
        } catch {
            let failure = ClipboardHistoryActionFailure(error)
            invalidateMaterializations(for: request.selection.entryID)
            await refreshForStoreChange()
            actionFailure = failure
            return false
        }
    }

    func setFileLocationPaused(_ selection: ClipboardHistoryFileLocationSelection, paused: Bool) async -> Bool {
        actionFailure = nil
        do {
            try await operations.setFileLocationPaused(selection, paused)
            invalidateMaterializations(for: selection.entryID)
            await refreshForStoreChange()
            return true
        } catch {
            let failure = ClipboardHistoryActionFailure(error)
            invalidateMaterializations(for: selection.entryID)
            await refreshForStoreChange()
            actionFailure = failure
            return false
        }
    }

    func createTagDefinition(
        named name: String,
        assigningTo entryID: ClipboardHistoryEntryID
    ) async -> Bool {
        actionFailure = nil
        do {
            let assignment = try await operations.createTagDefinition(
                name,
                entryID
            )
            upsertTagDefinition(assignment.definition)
            replaceEntry(assignment.entry)
            return true
        } catch {
            let failure = ClipboardHistoryActionFailure(error)
            // Creation can commit before its display reply discovers a
            // concurrent deletion. Read current definitions without restoring
            // either the stale assignment or a subsequently deleted tag.
            if let current = try? await operations.tagDefinitions() {
                tags = current
            }
            actionFailure = failure
            return false
        }
    }

    func renameTagDefinition(
        id: String,
        to name: String
    ) async -> Bool {
        actionFailure = nil
        do {
            let definition = try await operations.renameTagDefinition(
                id,
                name
            )
            upsertTagDefinition(definition)
            return true
        } catch {
            actionFailure = ClipboardHistoryActionFailure(error)
            return false
        }
    }

    func deleteTagDefinition(id: String) async -> Bool {
        actionFailure = nil
        do {
            _ = try await operations.deleteTagDefinition(id)
            tags.removeAll { $0.id == id }
            entries = entries.map { entry in
                guard entry.tagIDs.contains(id) else { return entry }
                return ClipboardHistoryEntry(
                    id: entry.id,
                    capturedAt: entry.capturedAt,
                    previewText: entry.previewText,
                    facets: entry.facets,
                    isFavorite: entry.isFavorite,
                    tagIDs: entry.tagIDs.subtracting([id]),
                    source: entry.source,
                    materializationRevision: entry.materializationRevision,
                    hasTextConflict: entry.hasTextConflict,
                    syncFiles: entry.syncFiles,
                    linkedFileLocations: entry.linkedFileLocations
                )
            }
            return true
        } catch {
            actionFailure = ClipboardHistoryActionFailure(error)
            return false
        }
    }

    func select(_ id: ClipboardHistoryEntryID) {
        guard entryIndexByID[id] != nil else { return }
        setSelectedID(id)
    }

    func moveSelection(by delta: Int) {
        guard !entries.isEmpty else {
            setSelectedID(nil)
            return
        }
        let current = selectedID.flatMap { entryIndexByID[$0] } ?? 0
        let next = min(max(current + delta, 0), entries.count - 1)
        setSelectedID(entries[next].id)
    }

    func moveSelectionToStart() {
        setSelectedID(entries.first?.id)
    }

    /// Steps the selection toward the end of the history, one honest step per
    /// call.
    ///
    /// Jumping straight to `entries.last` made the selected-card highlight
    /// claim the loaded prefix was the whole history: with one page loaded, the
    /// key landed on entry 100 of 2169 and presented it as the oldest one. So
    /// the first press only reaches the loaded tail, and a press that is
    /// *already* on the tail extends the prefix by exactly one page and follows
    /// it — the key can no longer describe a boundary that is only an artefact
    /// of how far paging has got.
    ///
    /// A failed paging attempt retains its cursor, so a later press is the
    /// retry; the selection stays where it is until a page actually lands.
    func moveTowardHistoryEnd() async {
        guard let tailID = entries.last?.id else {
            setSelectedID(nil)
            return
        }
        guard selectedID == tailID else {
            setSelectedID(tailID)
            return
        }
        switch pagingState {
        case .complete, .loading:
            // Nothing more to reach, or a fetch someone else started is already
            // in flight — `loadNextPage()` is single-flight and would return
            // without extending anything, leaving this press with no new tail
            // to follow.
            return
        case .moreAvailable, .failed:
            let loadedDepth = entries.count
            await loadNextPage()
            // Only actual growth is followed. A rebase onto the current index
            // generation may legally publish a replacement that is no deeper
            // than the prefix it replaces — retention can evict the tail while
            // the wall is open — and its tail is then a *different, newer*
            // entry, not more history. Following it by identity would move the
            // selection back toward the head while presenting it as the end,
            // which is the same lie in a new shape. A failed fetch grows
            // nothing either, so the selection stays.
            guard entries.count > loadedDepth,
                let deeperTailID = entries.last?.id
            else {
                return
            }
            setSelectedID(deeperTailID)
        }
    }

    /// Extends the loaded prefix by one page.
    ///
    /// This is the only fetch path for pages after the first one. It is
    /// single-flight: a second concurrent call returns immediately instead of
    /// issuing a second request for the same cursor, which is what makes it
    /// safe to drive from a key-repeat or from a scroll sentinel that appears
    /// and disappears while a fetch is already running.
    func loadNextPage() async {
        guard !isLoadingMore, let cursor = nextCursor else { return }

        let requestRevision = revision
        let requestQuery = query
        isLoadingMore = true
        pagingState = .loading
        defer {
            if requestRevision == revision {
                isLoadingMore = false
                pagingTask = nil
                if storeChangePending, !isRefreshingForStoreChange {
                    Task { [weak self] in
                        await self?.refreshForStoreChange()
                    }
                }
            }
        }
        do {
            let page = try await fetchPage(
                query: requestQuery,
                cursor: cursor
            )
            guard requestRevision == revision, requestQuery == query else {
                return
            }
            switch page.state {
            case .ready:
                if page.cursorDisposition == .restarted {
                    // The cursor was silently invalidated (a capture bumps the
                    // index generation), so this is the head of a *new*
                    // generation, not the continuation that was asked for.
                    // Appending it would splice the newest entries onto the
                    // oldest end of a newest-first prefix.
                    await rebase(
                        onto: page,
                        requestRevision: requestRevision,
                        requestQuery: requestQuery,
                        targetDepth: entries.count
                    )
                } else {
                    appendPage(page)
                }
            case .indexing:
                contentState = .indexing
                nextCursor = nil
                pagingState = .complete
            case .failed:
                // A search-index failure while paging is a boundary condition,
                // not a destructive one: the loaded entries stay on screen and
                // the cursor is retained so a retry can resume from here.
                pagingState = .failed
            }
        } catch {
            guard requestRevision == revision else { return }
            if error is CancellationError {
                // The canceller was this request's own driver (the sentinel's
                // view task, or an end-navigation task torn down with the
                // wall), not a newer request — those bump `revision`. The
                // cursor is untouched, so re-arm the boundary: leaving
                // `.loading` published would show a spinner nothing resolves.
                pagingState = .moreAvailable
            } else {
                pagingState = .failed
            }
        }
    }

    /// Legacy per-row trigger kept for the history popover, which still drives
    /// paging from the last visible row rather than from a tail sentinel. It
    /// only owns the "near the tail" policy; the fetch itself is
    /// `loadNextPage()`, so there is exactly one paging implementation.
    func prefetchIfNeeded(visibleID: ClipboardHistoryEntryID) async {
        guard let index = entryIndexByID[visibleID],
            index >= max(0, entries.count - Self.prefetchDistance)
        else {
            return
        }
        await loadNextPage()
    }

    private func appendPage(_ page: ClipboardHistoryPage) {
        var appended: [ClipboardHistoryEntry] = []
        appended.reserveCapacity(page.entries.count)
        var seenInPage = Set<ClipboardHistoryEntryID>(
            minimumCapacity: page.entries.count
        )
        for entry in page.entries {
            guard entryIndexByID[entry.id] == nil,
                seenInPage.insert(entry.id).inserted
            else { continue }
            appended.append(entry)
        }
        if !appended.isEmpty {
            let startIndex = entries.count
            entries.append(contentsOf: appended)
            for (offset, entry) in appended.enumerated() {
                entryIndexByID[entry.id] = startIndex + offset
            }
        }
        nextCursor = page.nextCursor
        pagingState = page.nextCursor == nil ? .complete : .moreAvailable
        reconcileSelection(preferredID: selectedID)
    }

    /// Rebuilds the loaded prefix against the current index generation after a
    /// cursor was invalidated, then publishes it in one step.
    ///
    /// `head` is the restarted page — the first page of the new generation. It
    /// is accumulated locally and the chain is followed until the accumulator
    /// holds more than `targetDepth` entries — for paging, the depth the user
    /// had already loaded plus one more page — or the chain ends. The entries
    /// currently on screen are untouched until that succeeds, so the wall
    /// never shows a half-rebased array — and a recovery
    /// that cannot reach the old depth keeps the old prefix rather than
    /// shrinking what the user can see.
    private func rebase(
        onto head: ClipboardHistoryPage,
        requestRevision: Int,
        requestQuery: ClipboardHistoryQuery,
        targetDepth: Int
    ) async {
        var restart = head
        var restartsRemaining = Self.rebaseRestartAllowance

        while true {
            let outcome = await walkRebaseChain(
                from: restart,
                targetDepth: targetDepth,
                requestRevision: requestRevision,
                requestQuery: requestQuery
            )
            switch outcome {
            case .rebuilt(let rebuiltEntries, let cursor):
                await commitRebase(
                    rebuiltEntries,
                    nextCursor: cursor,
                    requestRevision: requestRevision,
                    requestQuery: requestQuery
                )
                return
            case .budgetExhausted:
                // The new generation is deeper than one recovery is allowed to
                // walk. Publishing here would replace the visible prefix with a
                // shallower one, so keep the old entries and the old cursor and
                // let the user retry.
                pagingState = .failed
                return
            case .failed:
                pagingState = .failed
                return
            case .discarded:
                return
            case .restarted(let next):
                guard restartsRemaining > 0 else {
                    // The store is mutating faster than the prefix can be
                    // rebuilt. Keep the old entries and the old cursor and
                    // report a retryable failure instead of looping.
                    pagingState = .failed
                    return
                }
                restartsRemaining -= 1
                restart = next
            }
        }
    }

    /// Accumulates the new generation's prefix from `head` along its cursor,
    /// stopping as soon as it covers `targetDepth` plus one page. Publishes
    /// nothing: the caller decides what to do with the outcome.
    private func walkRebaseChain(
        from head: ClipboardHistoryPage,
        targetDepth: Int,
        requestRevision: Int,
        requestQuery: ClipboardHistoryQuery
    ) async -> RebaseChainOutcome {
        var rebasedEntries: [ClipboardHistoryEntry] = []
        var seenIDs: Set<ClipboardHistoryEntryID> = []
        var page = head
        var budget = Self.rebaseBudget(
            targetDepth: targetDepth,
            pageSize: head.entries.count
        )

        while true {
            for entry in page.entries {
                guard seenIDs.insert(entry.id).inserted else { continue }
                rebasedEntries.append(entry)
            }
            if rebasedEntries.count > targetDepth {
                return .rebuilt(rebasedEntries, page.nextCursor)
            }
            guard let cursor = page.nextCursor else {
                // The new generation genuinely has nothing more behind this
                // page, so a shallower prefix is the truth, not a shortfall.
                return .rebuilt(rebasedEntries, nil)
            }
            guard budget > 0 else { return .budgetExhausted }
            budget -= 1

            let fetched: ClipboardHistoryPage
            do {
                fetched = try await fetchPage(
                    query: requestQuery,
                    cursor: cursor
                )
            } catch {
                guard requestRevision == revision,
                    !(error is CancellationError)
                else {
                    return .discarded
                }
                return .failed
            }
            guard requestRevision == revision, requestQuery == query else {
                return .discarded
            }
            guard case .ready = fetched.state else {
                // The index went away mid-rebase. Keep what is on screen and
                // let the user retry rather than publishing a prefix that is
                // shallower than the one it would replace.
                return .failed
            }
            if fetched.cursorDisposition == .restarted {
                return .restarted(fetched)
            }
            page = fetched
        }
    }

    /// Publishes a rebuilt prefix in one step.
    ///
    /// The count is fetched *before* anything is published, because it belongs
    /// to the new generation: entries, cursor, total and paging state all have
    /// to become visible together or the footer would describe the old
    /// generation's result set for one frame. Selection is reconciled against
    /// the live `selectedID` rather than a value snapshotted before the awaits
    /// — the model is reentrant, so the user may well have picked a different
    /// card while the old entries were still on screen, and that choice wins.
    private func commitRebase(
        _ rebasedEntries: [ClipboardHistoryEntry],
        nextCursor cursor: ClipboardHistoryCursor?,
        requestRevision: Int,
        requestQuery: ClipboardHistoryQuery
    ) async {
        let refreshedCount = await Self.bestEffortCount(
            operations,
            requestQuery
        )
        guard requestRevision == revision, requestQuery == query else {
            return
        }
        invalidateChangedMaterializations(in: rebasedEntries)
        setEntries(rebasedEntries)
        nextCursor = cursor
        totalCount = refreshedCount
        pagingState = cursor == nil ? .complete : .moreAvailable
        contentState = entries.isEmpty ? .empty : .content
        reconcileSelection(preferredID: selectedID)
    }

    /// How many continuation fetches a rebase may spend: roughly one walk of
    /// the depth that was already loaded, plus one page of slack so the result
    /// reaches "old depth + one page", and never more than the hard limit.
    private static func rebaseBudget(
        targetDepth: Int,
        pageSize: Int
    ) -> Int {
        guard pageSize > 0 else { return 0 }
        let pages = (targetDepth + pageSize - 1) / pageSize
        return min(pages + 1, rebasePageBudgetLimit)
    }

    private func fetchPage(
        query requestQuery: ClipboardHistoryQuery,
        cursor: ClipboardHistoryCursor?
    ) async throws -> ClipboardHistoryPage {
        let task = Task {
            try await operations.page(requestQuery, cursor)
        }
        pagingTask = task
        // The task is unstructured so `loadFirstPage` can cancel a fetch it
        // does not await, but `Task.value` ignores the *caller's* cancellation:
        // without this handler a cancelled caller — the wall closing under a
        // ⌘→ step — would leave the request running and still publishing into a
        // hidden wall. Cancel it and keep awaiting, so the request is drained
        // rather than orphaned.
        return try await withTaskCancellationHandler {
            let page = try await task.value
            // Cancellation is best-effort inside the module, so a request that
            // ran to completion anyway must still be dropped here rather than
            // published: `loadNextPage` answers a `CancellationError` by
            // re-arming the boundary without touching the entries or cursor.
            try Task.checkCancellation()
            return page
        } onCancel: {
            task.cancel()
        }
    }

    /// Whether `mutation` can change *which* entries satisfy `query`, in which
    /// case the page has to be refetched instead of patched in place. Patching
    /// is the common path and is what keeps a deep scroll position (and the
    /// neighbouring selection) after deleting or favouriting one row — a blanket
    /// refetch would snap the wall back to the first page every time.
    static func requiresRefetch(
        for mutation: ClipboardHistoryMutation,
        query: ClipboardHistoryQuery
    ) -> Bool {
        switch mutation {
        case .delete:
            false
        case .setFavorite:
            query.favoritesOnly
        case .setTags:
            query.tagID != nil
        case .editText:
            !query.text.isEmpty
        }
    }

    func apply(_ mutation: ClipboardHistoryMutation) async {
        actionFailure = nil
        do {
            let outcome = try await operations.apply(mutation)
            switch outcome {
            case .updated(let entry):
                var payloadChanged = mutation.changesPayload
                if let index = entryIndexByID[entry.id] {
                    payloadChanged = payloadChanged || !Self.payloadIdentityMatches(entries[index], entry)
                    entries[index] = entry
                }
                invalidateMaterializations(
                    for: entry.id,
                    payloadChanged: payloadChanged
                )
                if Self.requiresRefetch(for: mutation, query: query) {
                    await loadFirstPage(preservingSelection: true)
                }
            case .deleted:
                let entryID = mutation.entryID
                let deletedIndex = entryIndexByID[entryID]
                let deletedSourceID = deletedIndex.map {
                    entries[$0].source.sourceID
                }
                if let deletedIndex {
                    entries.remove(at: deletedIndex)
                    entryIndexByID.removeValue(forKey: entryID)
                    for index in deletedIndex..<entries.count {
                        entryIndexByID[entries[index].id] = index
                    }
                }
                if let deletedSourceID {
                    decrementSource(deletedSourceID)
                }
                if deletedIndex != nil, let current = totalCount {
                    // The row was part of this query's result set, and a delete
                    // never triggers a refetch, so the total has to be adjusted
                    // here or it stays stale for the rest of the session.
                    totalCount = max(0, current - 1)
                }
                invalidateMaterializations(for: entryID)
                if selectedID == entryID {
                    let replacementIndex = min(
                        deletedIndex ?? 0,
                        max(0, entries.count - 1)
                    )
                    setSelectedID(
                        entries.indices.contains(replacementIndex)
                            ? entries[replacementIndex].id
                            : nil
                    )
                }
                if entries.isEmpty {
                    contentState = .empty
                }
            case .notFound:
                break
            }
        } catch {
            actionFailure = ClipboardHistoryActionFailure(error)
        }
    }

    func previewMaterialization(for entryID: ClipboardHistoryEntryID) async -> ClipboardHistoryMaterialization? {
        for _ in 0..<2 {
            guard !Task.isCancelled else { return nil }
            let value = await materialization(for: entryID, purpose: .fullPreview)
            guard !Task.isCancelled else { return nil }
            if let value { return value }
            if actionFailure != nil { return nil }
        }
        actionFailure = .previewChanged
        return nil
    }

    func materialization(
        for entryID: ClipboardHistoryEntryID,
        purpose: ClipboardHistoryMaterializationPurpose,
        usesCache: Bool = true,
        recordsFailure: Bool = true
    ) async -> ClipboardHistoryMaterialization? {
        let key = MaterializationKey(entryID: entryID, purpose: purpose)
        if usesCache, let cached = materializationCache[key] {
            touchMaterialization(key)
            return cached
        }
        let requestRevision = revision
        let requestMaterializationGeneration = materializationGeneration
        let requestEntryGeneration = entryMaterializationGenerations[entryID, default: 0]
        let requestWasUnlisted = entryIndexByID[entryID] == nil
        let requestUnlistedGeneration = unlistedMaterializationGeneration
        if recordsFailure {
            actionFailure = nil
        }
        inFlightMaterializationCounts[entryID, default: 0] += 1
        defer {
            finishInFlightMaterialization(for: entryID)
        }
        do {
            let value = try await operations.materialize(
                ClipboardHistoryMaterializationRequest(
                    entryID: entryID,
                    purpose: purpose
                )
            )
            guard !usesCache || (requestMaterializationGeneration == materializationGeneration
                && requestEntryGeneration == entryMaterializationGenerations[entryID, default: 0]
                && (!requestWasUnlisted || requestUnlistedGeneration == unlistedMaterializationGeneration)) else {
                return nil
            }
            if usesCache, requestRevision == revision {
                cacheMaterialization(value, for: key)
            }
            switch purpose {
            case .hostAction, .plainTextPaste:
                recordPlainTextEligibility(
                    Self.supportsPlainTextPaste(value),
                    for: entryID
                )
            case .preview:
                if Self.supportsPlainTextPaste(value) {
                    recordPlainTextEligibility(true, for: entryID)
                }
            case .normalPaste, .fullPreview:
                break
            }
            return value
        } catch {
            if recordsFailure, requestRevision == revision,
               (!usesCache || (requestMaterializationGeneration == materializationGeneration
                && requestEntryGeneration == entryMaterializationGenerations[entryID, default: 0]
                && (!requestWasUnlisted || requestUnlistedGeneration == unlistedMaterializationGeneration))) {
                actionFailure = ClipboardHistoryActionFailure(error)
            }
            return nil
        }
    }

    /// Ensures `plainTextEligibility[entry.id]` is known without decrypting
    /// full-resolution image bitmaps or resolving file references. Called only
    /// for the currently selected entry so the ⌥↵ hint stays accurate without
    /// mounting eager `.hostAction` materializations on every card.
    func ensurePlainTextEligibility(for entry: ClipboardHistoryEntry) async {
        let entryID = entry.id
        if plainTextEligibility[entryID] != nil {
            syncSelectedSupportsPlainTextPaste()
            return
        }
        guard entry.facets.contains(.text) else {
            recordPlainTextEligibility(false, for: entryID)
            return
        }
        let requestMaterializationGeneration = materializationGeneration
        let requestEntryGeneration = entryMaterializationGenerations[entryID, default: 0]
        let requestWasUnlisted = entryIndexByID[entryID] == nil
        let requestUnlistedGeneration = unlistedMaterializationGeneration
        inFlightMaterializationCounts[entryID, default: 0] += 1
        defer {
            finishInFlightMaterialization(for: entryID)
        }
        do {
            let value = try await operations.materialize(
                ClipboardHistoryMaterializationRequest(
                    entryID: entryID,
                    purpose: .plainTextPaste
                )
            )
            guard requestMaterializationGeneration == materializationGeneration
                && requestEntryGeneration == entryMaterializationGenerations[entryID, default: 0]
                && (!requestWasUnlisted || requestUnlistedGeneration == unlistedMaterializationGeneration)
            else {
                return
            }
            recordPlainTextEligibility(
                Self.supportsPlainTextPaste(value),
                for: entryID
            )
        } catch ClipboardHistoryModuleError.operationUnavailable {
            guard requestMaterializationGeneration == materializationGeneration
                && requestEntryGeneration == entryMaterializationGenerations[entryID, default: 0]
                && (!requestWasUnlisted || requestUnlistedGeneration == unlistedMaterializationGeneration)
            else {
                return
            }
            recordPlainTextEligibility(false, for: entryID)
        } catch {
            return
        }
    }

    func cachedMaterialization(
        for entryID: ClipboardHistoryEntryID,
        purpose: ClipboardHistoryMaterializationPurpose
    ) -> ClipboardHistoryMaterialization? {
        materializationCache[
            MaterializationKey(entryID: entryID, purpose: purpose)
        ]
    }

    /// Whether the entry is known to paste as plain text: its materialization
    /// had exact text on every item. False until known.
    func supportsPlainTextPaste(
        for entryID: ClipboardHistoryEntryID
    ) -> Bool {
        plainTextEligibility[entryID] ?? false
    }

    private static func supportsPlainTextPaste(
        _ materialization: ClipboardHistoryMaterialization
    ) -> Bool {
        guard let texts = materialization.exactTexts else { return false }
        return !materialization.items.isEmpty
            && texts.count == materialization.items.count
    }

    /// The search index's state, read without running a query.
    func searchIndexStatus() async -> ClipboardHistorySearchIndexStatus? {
        await operations.status().searchIndex
    }

    /// Starts rebuilding a failed search index, then runs the current query
    /// again so it follows the rebuild instead of the failure. Returns false
    /// when the module refused to start, which leaves the state as it was.
    /// Single flight: a call while one is in progress returns true at once.
    @discardableResult
    func retrySearchIndex() async -> Bool {
        guard !isRetryingSearchIndex else { return true }
        isRetryingSearchIndex = true
        defer { isRetryingSearchIndex = false }
        do {
            _ = try await operations.retrySearchIndex()
        } catch {
            return false
        }
        await loadFirstPage(preservingSelection: true)
        return true
    }

    private func loadFirstPage(preservingSelection: Bool) async {
        invalidateUnlistedMaterializations()
        // This load reads the store after any change announced so far.
        storeChangePending = false
        firstPageTask?.cancel()
        pagingTask?.cancel()
        pagingTask = nil
        revision += 1
        let requestRevision = revision
        let preferredSelection = preservingSelection ? selectedID : nil
        let requestQuery = query
        nextCursor = nil
        isLoadingMore = false
        pagingState = .loading
        actionFailure = nil
        if entries.isEmpty {
            contentState = .loading
        }
        // `totalCount` is deliberately not cleared here. The entries currently
        // on screen stay visible until the new page lands, so blanking the
        // total first would make the pair disagree — and flicker — for the
        // duration of the load. Both are replaced together below.

        let task = Task { () throws -> FirstPageResult in
            let status = await operations.status()
            try Task.checkCancellation()
            guard status.availability == .ready else {
                return FirstPageResult(status: status)
            }
            async let page = operations.page(requestQuery, nil)
            async let definitions = operations.tagDefinitions()
            async let summaries = operations.sourceSummaries()
            // Counting runs beside the page but can only ever contribute a
            // value: a count failure leaves the total unknown and must not
            // fail the page it accompanies.
            async let count = Self.bestEffortCount(
                operations,
                requestQuery
            )
            let (loadedPage, loadedTags, loadedSources, loadedCount) =
                try await (page, definitions, summaries, count)
            try Task.checkCancellation()
            return FirstPageResult(
                status: status,
                page: loadedPage,
                tags: loadedTags,
                sources: loadedSources,
                totalCount: loadedCount
            )
        }
        firstPageTask = task
        defer {
            if requestRevision == revision {
                firstPageTask = nil
            }
        }
        do {
            let result = try await task.value
            guard requestRevision == revision, requestQuery == query else {
                return
            }
            let status = result.status
            guard status.availability == .ready else {
                invalidateAllMaterializations()
                setEntries([])
                setSelectedID(nil)
                contentState = .unavailable(status.reason)
                pagingState = .complete
                totalCount = nil
                return
            }
            guard let loadedPage = result.page else {
                pagingState = .complete
                totalCount = nil
                return
            }
            totalCount = result.totalCount
            tags = result.tags
            sources = result.sources.map {
                ClipboardHistoryPresentationSource(
                    id: $0.id,
                    bundleID: $0.bundleIdentifier,
                    name: Self.sourceName(for: $0),
                    count: $0.count
                )
            }
            switch loadedPage.state {
            case .ready:
                invalidateChangedMaterializations(in: loadedPage.entries)
                setEntries(loadedPage.entries)
                nextCursor = loadedPage.nextCursor
                pagingState = loadedPage.nextCursor == nil
                    ? .complete
                    : .moreAvailable
                contentState = entries.isEmpty ? .empty : .content
                reconcileSelection(preferredID: preferredSelection)
            case .indexing:
                invalidateChangedMaterializations(in: [])
                setEntries([])
                setSelectedID(nil)
                nextCursor = nil
                pagingState = .complete
                totalCount = nil
                contentState = .indexing
            case .failed(let failure):
                invalidateChangedMaterializations(in: [])
                setEntries([])
                setSelectedID(nil)
                nextCursor = nil
                pagingState = .complete
                totalCount = nil
                contentState = .searchUnavailable(failure)
            }
        } catch {
            // Only a newer load cancels this one, and it bumps the revision
            // first and publishes itself. A cancellation that still arrives at
            // the current revision came from below, and nothing else would
            // settle this load.
            guard requestRevision == revision else { return }
            invalidateAllMaterializations()
            setEntries([])
            setSelectedID(nil)
            nextCursor = nil
            pagingState = .complete
            totalCount = nil
            contentState = .unavailable(nil)
            actionFailure = ClipboardHistoryActionFailure(error)
        }
    }

    private nonisolated static func bestEffortCount(
        _ operations: ClipboardHistoryPresentationOperations,
        _ query: ClipboardHistoryQuery
    ) async -> Int? {
        try? await operations.count(query)
    }

    private func setEntries(_ newEntries: [ClipboardHistoryEntry]) {
        entries = newEntries
        var indexByID = Dictionary<ClipboardHistoryEntryID, Int>(
            minimumCapacity: newEntries.count
        )
        for (index, entry) in newEntries.enumerated() where indexByID[entry.id] == nil {
            indexByID[entry.id] = index
        }
        entryIndexByID = indexByID
    }

    private func setSelectedID(_ newID: ClipboardHistoryEntryID?) {
        guard selectedID != newID else { return }
        selectedID = newID
        syncSelectedSupportsPlainTextPaste()
    }

    private func recordPlainTextEligibility(
        _ isEligible: Bool,
        for entryID: ClipboardHistoryEntryID
    ) {
        if plainTextEligibility[entryID] != isEligible {
            plainTextEligibility[entryID] = isEligible
        }
        if entryID == selectedID, selectedSupportsPlainTextPaste != isEligible {
            selectedSupportsPlainTextPaste = isEligible
        }
    }

    private func syncSelectedSupportsPlainTextPaste() {
        let next = selectedID.flatMap { plainTextEligibility[$0] } ?? false
        if selectedSupportsPlainTextPaste != next {
            selectedSupportsPlainTextPaste = next
        }
    }

    private func finishInFlightMaterialization(
        for entryID: ClipboardHistoryEntryID
    ) {
        let remaining = (inFlightMaterializationCounts[entryID] ?? 1) - 1
        if remaining <= 0 {
            inFlightMaterializationCounts.removeValue(forKey: entryID)
            if entryIndexByID[entryID] == nil {
                entryMaterializationGenerations.removeValue(forKey: entryID)
            }
        } else {
            inFlightMaterializationCounts[entryID] = remaining
        }
    }

    private func reconcileSelection(
        preferredID: ClipboardHistoryEntryID?
    ) {
        if let preferredID, entryIndexByID[preferredID] != nil {
            setSelectedID(preferredID)
        } else {
            setSelectedID(entries.first?.id)
        }
    }

    private static func payloadIdentityMatches(
        _ lhs: ClipboardHistoryEntry,
        _ rhs: ClipboardHistoryEntry
    ) -> Bool {
        guard lhs.materializationRevision == rhs.materializationRevision else {
            return false
        }
        if lhs.syncFiles.isEmpty, rhs.syncFiles.isEmpty,
            lhs.linkedFileLocations.isEmpty, rhs.linkedFileLocations.isEmpty
        {
            return true
        }
        return lhs.filePresentationIdentity == rhs.filePresentationIdentity
    }

    /// Drops what is cached for `entryID`. Its plain-text eligibility goes
    /// too, unless the change left the payload alone.
    private func invalidateMaterializations(
        for entryID: ClipboardHistoryEntryID,
        payloadChanged: Bool = true
    ) {
        guard payloadChanged else { return }
        let isListed = entryIndexByID[entryID] != nil
        if isListed || inFlightMaterializationCounts[entryID, default: 0] > 0 {
            entryMaterializationGenerations[entryID, default: 0] &+= 1
        } else {
            entryMaterializationGenerations.removeValue(forKey: entryID)
        }
        if isListed {
            entryInvalidationTick &+= 1
        }
        if !materializationCache.isEmpty {
            materializationCache = materializationCache.filter {
                $0.key.entryID != entryID
            }
            materializationOrder.removeAll { $0.entryID == entryID }
        }
        plainTextEligibility.removeValue(forKey: entryID)
        syncSelectedSupportsPlainTextPaste()
    }

    private func invalidateAllMaterializations() {
        materializationGeneration &+= 1
        entryMaterializationGenerations.removeAll()
        decodedPreviewCache.removeAllObjects()
        materializationCache.removeAll()
        materializationOrder.removeAll()
        plainTextEligibility.removeAll()
        syncSelectedSupportsPlainTextPaste()
    }

    private func invalidateChangedMaterializations(
        in incoming: [ClipboardHistoryEntry]
    ) {
        unlistedMaterializationGeneration &+= 1
        if incoming.isEmpty {
            for oldEntry in entries {
                let id = oldEntry.id
                if inFlightMaterializationCounts[id, default: 0] > 0 {
                    entryMaterializationGenerations[id, default: 0] &+= 1
                } else {
                    entryMaterializationGenerations.removeValue(forKey: id)
                }
            }
            if !entryMaterializationGenerations.isEmpty {
                entryMaterializationGenerations = entryMaterializationGenerations.filter {
                    inFlightMaterializationCounts[$0.key, default: 0] > 0
                }
            }
            materializationCache.removeAll()
            materializationOrder.removeAll()
            plainTextEligibility.removeAll()
            syncSelectedSupportsPlainTextPaste()
            return
        }

        var incomingIDs = Set<ClipboardHistoryEntryID>(
            minimumCapacity: incoming.count
        )
        var changedIDs = Set<ClipboardHistoryEntryID>()
        var invalidatedVisibleEntry = false

        for entry in incoming {
            incomingIDs.insert(entry.id)
            if let oldIndex = entryIndexByID[entry.id],
                !Self.payloadIdentityMatches(entries[oldIndex], entry)
            {
                changedIDs.insert(entry.id)
                entryMaterializationGenerations[entry.id, default: 0] &+= 1
                invalidatedVisibleEntry = true
            }
        }

        for oldEntry in entries where !incomingIDs.contains(oldEntry.id) {
            let id = oldEntry.id
            if inFlightMaterializationCounts[id, default: 0] > 0 {
                entryMaterializationGenerations[id, default: 0] &+= 1
            } else {
                entryMaterializationGenerations.removeValue(forKey: id)
            }
        }

        if !entryMaterializationGenerations.isEmpty {
            entryMaterializationGenerations = entryMaterializationGenerations.filter {
                incomingIDs.contains($0.key)
                    || inFlightMaterializationCounts[$0.key, default: 0] > 0
            }
        }

        if invalidatedVisibleEntry {
            entryInvalidationTick &+= 1
        }

        pruneMaterializations { id in
            incomingIDs.contains(id) && !changedIDs.contains(id)
        }
    }

    /// Unlisted requests have no published content token to compare. Keep
    /// their conservative invalidation separate from visible card identity.
    private func invalidateUnlistedMaterializations() {
        unlistedMaterializationGeneration &+= 1
        pruneMaterializations { entryIndexByID[$0] != nil }
    }

    private func cacheMaterialization(
        _ value: ClipboardHistoryMaterialization,
        for key: MaterializationKey
    ) {
        if materializationCache.updateValue(value, forKey: key) == nil {
            materializationOrder.append(key)
        } else {
            touchMaterialization(key)
        }
        while materializationOrder.count > Self.materializationCacheLimit {
            let evicted = materializationOrder.removeFirst()
            materializationCache.removeValue(forKey: evicted)
        }
    }

    private func touchMaterialization(_ key: MaterializationKey) {
        guard let index = materializationOrder.firstIndex(of: key) else {
            return
        }
        materializationOrder.append(materializationOrder.remove(at: index))
    }

    /// Keeps what is cached for the entries `isKept` accepts and drops the
    /// rest, along with their plain-text eligibility.
    private func pruneMaterializations(
        keeping isKept: (ClipboardHistoryEntryID) -> Bool
    ) {
        if !materializationCache.isEmpty {
            materializationCache = materializationCache.filter {
                isKept($0.key.entryID)
            }
        }
        if !materializationOrder.isEmpty {
            materializationOrder.removeAll { !isKept($0.entryID) }
        }
        if !plainTextEligibility.isEmpty {
            plainTextEligibility = plainTextEligibility.filter { isKept($0.key) }
        }
        syncSelectedSupportsPlainTextPaste()
    }

    private func upsertTagDefinition(
        _ definition: ClipboardHistoryTagDefinition
    ) {
        if let index = tags.firstIndex(where: {
            $0.id == definition.id
        }) {
            tags[index] = definition
        } else {
            tags.append(definition)
        }
    }

    private func replaceEntry(_ entry: ClipboardHistoryEntry) {
        guard let index = entryIndexByID[entry.id] else {
            return
        }
        let payloadChanged = !Self.payloadIdentityMatches(entries[index], entry)
        entries[index] = entry
        invalidateMaterializations(for: entry.id, payloadChanged: payloadChanged)
    }

    private static func sourceName(
        for summary: ClipboardHistorySourceSummary
    ) -> String {
        switch summary.id {
        case .application(let bundleIdentifier):
            return summary.displayName ?? bundleIdentifier
        case .universalClipboard:
            return L(.clipboardSourceUniversal)
        case .unknown:
            return L(.clipboardSourceUnknown)
        }
    }

    private func decrementSource(_ sourceID: ClipboardHistorySourceID) {
        guard let index = sources.firstIndex(where: {
            $0.id == sourceID
        }) else {
            return
        }
        let source = sources[index]
        if source.count == 1 {
            sources.remove(at: index)
        } else {
            sources[index] = ClipboardHistoryPresentationSource(
                id: source.id,
                bundleID: source.bundleID,
                name: source.name,
                count: source.count - 1
            )
        }
    }
}

/// How a walk of a restarted cursor chain ended. Only `.rebuilt` is publishable
/// — every other outcome deliberately leaves the visible prefix alone.
private enum RebaseChainOutcome {
    /// The prefix was rebuilt to at least the previous depth, or the chain
    /// genuinely ended before reaching it.
    case rebuilt([ClipboardHistoryEntry], ClipboardHistoryCursor?)
    /// A further `.restarted` page arrived while walking.
    case restarted(ClipboardHistoryPage)
    /// The fetch budget ran out before the previous depth was covered.
    case budgetExhausted
    /// The walk failed in a way the user can retry.
    case failed
    /// The request went stale (revision or query changed, or it was cancelled);
    /// nothing may be published and no state may be touched.
    case discarded
}

/// Everything one first-page load resolves in a single cancellable unit. The
/// count is optional rather than throwing because it is best-effort: it can go
/// missing without invalidating the page it travelled with.
private struct FirstPageResult: Sendable {
    let status: ClipboardHistoryStatus
    let page: ClipboardHistoryPage?
    let tags: [ClipboardHistoryTagDefinition]
    let sources: [ClipboardHistorySourceSummary]
    let totalCount: Int?

    init(
        status: ClipboardHistoryStatus,
        page: ClipboardHistoryPage? = nil,
        tags: [ClipboardHistoryTagDefinition] = [],
        sources: [ClipboardHistorySourceSummary] = [],
        totalCount: Int? = nil
    ) {
        self.status = status
        self.page = page
        self.tags = tags
        self.sources = sources
        self.totalCount = totalCount
    }
}

private struct MaterializationKey: Hashable {
    let entryID: ClipboardHistoryEntryID
    let purpose: ClipboardHistoryMaterializationPurpose
}

private extension ClipboardHistoryMutation {
    var entryID: ClipboardHistoryEntryID {
        switch self {
        case .delete(let entryID),
             .setFavorite(let entryID, _),
             .setTags(let entryID, _),
             .editText(let entryID, _):
            entryID
        }
    }

    /// Whether the mutation can change what the entry pastes. A favorite or
    /// a tag cannot.
    var changesPayload: Bool {
        switch self {
        case .delete, .editText:
            true
        case .setFavorite, .setTags:
            false
        }
    }
}
