import CoreData
import Darwin
import Foundation
import PluginInterface
import SwiftData
import OSLog
import Observation
import os

private let logger = Logger(subsystem: "dev.bybee.AnyDoor", category: "hosts")

/// Errors originating in HostsManager itself (as opposed to the writer/backup).
enum HostsManagerError: Error {
    /// Reading the live `/etc/hosts` failed, so we cannot safely compose or write.
    case liveReadFailed
    case liveChanged
    case unsafeManagedBlock
}

/// Single source of truth for host profiles. SwiftData-backed, @MainActor.
/// Persisted state always equals what was successfully applied to the system.
@Observable @MainActor
final class HostsManager {
    struct LiveFileSignature: Equatable {
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
        let inode: UInt64

        static func statPath(_ path: String) -> LiveFileSignature? {
            var st = stat()
            guard fstatat(AT_FDCWD, path, &st, 0) == 0 else { return nil }
            return LiveFileSignature(
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                size: st.st_size,
                inode: st.st_ino
            )
        }
    }

    static func makeDefault(host: PluginHostContext) -> HostsManager {
        HostsManager(
            makeWriter: {
                if host.helper.readiness() == .enabled {
                    return PrivilegedHostsWriter(host: host)
                }
                return AppleScriptWriter(host: host)
            },
            backup: HostsBackupStore.makeDefault(),
            readLiveHosts: {
                try String(
                    contentsOf: URL(fileURLWithPath: "/etc/hosts"),
                    encoding: .utf8
                )
            },
            liveFileSignature: {
                LiveFileSignature.statPath("/etc/hosts")
            },
            host: host
        )
    }

    private(set) var profiles: [HostProfile] = []
    /// System content (prefix + suffix) shown read-only in the UI.
    private(set) var systemHosts: String = ""
    private(set) var lastError: String?

    private let makeWriter: () -> HostsWriter
    private let backup: HostsBackupStore
    private let readLiveHosts: () throws -> String
    private let liveFileSignature: (() -> LiveFileSignature?)?
    private let host: PluginHostContext?
    private var modelContainer: ModelContainer?
    private var liveSnapshot: String?
    private var parsedLiveSnapshot: String?
    private var lastLiveSignature: LiveFileSignature?
    private var hasLoadedOnce = false
    private var needsLocalReload = false
    @ObservationIgnored private let externalSaveDirty = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored private let suppressingSaveNotification = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored private var contextSaveObserver: HostsContextSaveObserverToken?

    // MARK: - Debounce / serialization state
    private let debounceInterval: Duration
    private var acceptsMutations = false
    private var applyPending = false
    private var applyTask: Task<Void, Never>?
    private var activeDirectOperations = 0
    private var operationDrainWaiters: [CheckedContinuation<Void, Never>] = []
    /// Result of the most recent `applyAndPersist`; read by callers that must act
    /// only on a successful system write (e.g. `deleteProfile`).
    private var lastApplySucceeded = false

    // MARK: - Init

    init(makeWriter: @escaping () -> HostsWriter,
         backup: HostsBackupStore,
         readLiveHosts: @escaping () throws -> String,
         debounceInterval: Duration = .milliseconds(150),
         liveFileSignature: (() -> LiveFileSignature?)? = nil,
         host: PluginHostContext? = nil) {
        self.makeWriter = makeWriter
        self.backup = backup
        self.readLiveHosts = readLiveHosts
        self.debounceInterval = debounceInterval
        self.liveFileSignature = liveFileSignature
        self.host = host
    }

    convenience init(writer: HostsWriter,
                     backup: HostsBackupStore,
                     readLiveHosts: @escaping () throws -> String,
                     debounceInterval: Duration = .milliseconds(150),
                     host: PluginHostContext? = nil) {
        self.init(makeWriter: { writer }, backup: backup, readLiveHosts: readLiveHosts,
                  debounceInterval: debounceInterval, liveFileSignature: nil, host: host)
    }

    func bootstrap(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        acceptsMutations = true
        installContextSaveObserver()
        needsLocalReload = true
        reload()
    }

    private func installContextSaveObserver() {
        let dirtyFlag = externalSaveDirty
        let suppressFlag = suppressingSaveNotification
        let observer = NotificationCenter.default.addObserver(
            forName: NSManagedObjectContext.didSaveObjectsNotification,
            object: nil,
            queue: nil
        ) { _ in
            if !suppressFlag.withLock({ $0 }) {
                dirtyFlag.withLock { $0 = true }
            }
        }
        contextSaveObserver = HostsContextSaveObserverToken(observer: observer)
    }

    /// Stop accepting mutations, cancel work that has not reached the writer,
    /// and wait for any already-started system write to finish. A write that
    /// crossed the external boundary is drained instead of abandoned so the
    /// persisted profile state can still match `/etc/hosts`.
    func prepareForDeactivation() async {
        acceptsMutations = false
        applyPending = false
        lastApplySucceeded = false

        let pendingApply = applyTask
        pendingApply?.cancel()
        await pendingApply?.value

        await waitForDirectOperationsToDrain()

        if modelContainer?.mainContext.hasChanges == true {
            modelContainer?.mainContext.rollback()
            needsLocalReload = true
            reload()
        }
    }

    /// A failed transactional uninstall leaves the plugin installed, so its
    /// manager must accept mutations again without requiring a reinstall.
    func resumeAfterFailedDeactivation() {
        acceptsMutations = true
    }

    func reload() {
        guard let context = modelContainer?.mainContext else { return }
        let currentSignature = liveFileSignature?()
        let hasExternalSave = externalSaveDirty.withLock { $0 }
        if hasLoadedOnce,
           !needsLocalReload,
           !hasExternalSave,
           lastError == nil,
           liveSnapshot != nil,
           parsedLiveSnapshot == liveSnapshot,
           applyTask == nil,
           activeDirectOperations == 0,
           !context.hasChanges,
           let currentSignature,
           currentSignature == lastLiveSignature {
            return
        }
        needsLocalReload = false
        externalSaveDirty.withLock { $0 = false }
        do {
            let fetched = try context.fetch(
                FetchDescriptor<HostProfile>(sortBy: [SortDescriptor(\.displayOrder)])
            )
            if !hasLoadedOnce || fetched.map(\.id) != profiles.map(\.id) {
                profiles = fetched
            }
            guard applyTask == nil, activeDirectOperations == 0 else { return }
            if hasLoadedOnce,
               lastError == nil,
               liveSnapshot != nil,
               parsedLiveSnapshot == liveSnapshot,
               let currentSignature,
               currentSignature == lastLiveSignature {
                return
            }
            let live = try readLive()
            if live == liveSnapshot && parsedLiveSnapshot == live {
                lastLiveSignature = liveFileSignature?() ?? currentSignature
                hasLoadedOnce = true
                return
            }
            let parsed: HostsFile.Parsed
            let recovered: [(name: String?, content: String)]
            do {
                (parsed, recovered) = try HostsFile.parseForRecovery(in: live)
            } catch {
                if systemHosts != live {
                    systemHosts = live
                }
                parsedLiveSnapshot = nil
                throw HostsManagerError.unsafeManagedBlock
            }
            let nextSystemHosts = [parsed.prefix, parsed.suffix].filter { !$0.isEmpty }.joined(separator: "\n")
            if systemHosts != nextSystemHosts {
                systemHosts = nextSystemHosts
            }
            parsedLiveSnapshot = live
            guard live != liveSnapshot else {
                lastLiveSignature = liveFileSignature?() ?? currentSignature
                hasLoadedOnce = true
                return
            }

            var matched = Set<UUID>()
            var liveOrder: [HostProfile] = []
            var workingProfiles = fetched
            for entry in recovered {
                let name = entry.name ?? L(host, .hostsProfileRecoveredName)
                let content = HostsFile.trimSurroundingNewlines(entry.content)
                let profile: HostProfile
                if let existing = workingProfiles.first(where: {
                    !matched.contains($0.id) && ($0.name == name || entry.name == nil)
                        && HostsFile.trimSurroundingNewlines($0.content) == content
                }) {
                    profile = existing
                } else {
                    profile = HostProfile(
                        name: name, content: content,
                        displayOrder: (workingProfiles.map(\.displayOrder).max() ?? 0) + 100
                    )
                    context.insert(profile)
                    workingProfiles.append(profile)
                }
                matched.insert(profile.id)
                liveOrder.append(profile)
            }
            let reordered = liveOrder + workingProfiles.filter { !matched.contains($0.id) }
            if reordered.map(\.id) != profiles.map(\.id) {
                profiles = reordered
            }
            for (index, profile) in reordered.enumerated() {
                profile.displayOrder = Double(index + 1) * 100
            }
            for profile in reordered where HostsFile.hasNonWhitespace(profile.content) {
                profile.isActive = matched.contains(profile.id)
            }
            if context.hasChanges {
                do {
                    suppressingSaveNotification.withLock { $0 = true }
                    defer { suppressingSaveNotification.withLock { $0 = false } }
                    try context.save()
                } catch {
                    context.rollback()
                    profiles = try context.fetch(
                        FetchDescriptor<HostProfile>(sortBy: [SortDescriptor(\.displayOrder)])
                    )
                    throw error
                }
            }
            liveSnapshot = live
            lastLiveSignature = liveFileSignature?() ?? currentSignature
            hasLoadedOnce = true
        } catch {
            liveSnapshot = nil
            parsedLiveSnapshot = nil
            lastLiveSignature = nil
            lastError = message(for: error)
        }
    }

    func refresh() {
        needsLocalReload = true
        lastLiveSignature = nil
        reload()
    }

    @discardableResult
    func createProfile(name: String, content: String = "") -> HostProfile? {
        guard acceptsMutations, let context = modelContainer?.mainContext else { return nil }
        let nextOrder = (profiles.map(\.displayOrder).max() ?? 0) + 100
        let profile = HostProfile(name: name, content: content, displayOrder: nextOrder)
        context.insert(profile)
        try? context.save()
        needsLocalReload = true
        reload()
        return profiles.first { $0.id == profile.id }
    }

    @discardableResult
    func duplicateProfile(_ profile: HostProfile) -> HostProfile? {
        guard acceptsMutations, let context = modelContainer?.mainContext else { return nil }
        let nextOrder = (profiles.map(\.displayOrder).max() ?? 0) + 100
        let duplicate = HostProfile(
            name: copyName(for: profile.name),
            content: profile.content,
            isActive: false,
            displayOrder: nextOrder
        )
        context.insert(duplicate)
        try? context.save()
        needsLocalReload = true
        reload()
        return profiles.first { $0.id == duplicate.id }
    }

    func deleteProfile(_ profile: HostProfile) async {
        guard acceptsMutations, let context = modelContainer?.mainContext else { return }
        if profile.isActive {
            profile.isActive = false
            let applied = await scheduleApply()
            guard acceptsMutations else { return }
            guard applied, !profile.isActive else {
                if lastError == nil { lastError = L(host, .hostsErrorDeleteFailed) }
                return
            }
        }
        context.delete(profile)
        try? context.save()
        needsLocalReload = true
        reload()
    }

    private func copyName(for name: String) -> String {
        let base = L(host, .hostsProfileCopyName, name)
        let existing = Set(profiles.map(\.name))
        guard existing.contains(base) else { return base }
        var index = 2
        while existing.contains("\(base) \(index)") {
            index += 1
        }
        return "\(base) \(index)"
    }

    /// Edit a profile. Persists immediately; re-applies only if active.
    func updateProfile(_ profile: HostProfile, name: String, content: String) async {
        guard acceptsMutations else { return }
        profile.name = name
        profile.content = content
        profile.updatedAt = Date()
        if profile.isActive {
            await scheduleApply()
        } else {
            try? modelContainer?.mainContext.save()
            needsLocalReload = true
            reload()
        }
    }

    /// Toggle activation. Applies first; persists only on success.
    func setActive(_ profile: HostProfile, _ active: Bool) async {
        guard acceptsMutations else { return }
        profile.isActive = active
        await scheduleApply()
        if let lastError { host?.showToast(.failure(lastError)) }
    }

    /// Edit the system portion of `/etc/hosts` in place. The edited content
    /// becomes the new prefix; AnyDoor's managed block (active profiles) is
    /// re-appended so user profiles survive a system-hosts edit.
    func updateSystemHosts(_ newContent: String, replacing expectedSystemContent: String) async {
        guard acceptsMutations else { return }
        // Serialize against any in-flight composed apply.
        await applyTask?.value
        await waitForDirectOperationsToDrain()
        guard beginDirectOperation() else { return }
        defer { endDirectOperation() }

        var backupError: Error?
        do {
            try backup.ensureOriginalBackup()
        } catch {
            backupError = error
            logger.warning("Backup creation failed: \(error)")
        }
        do {
            guard systemHosts == expectedSystemContent else { throw HostsManagerError.liveChanged }
            try await composeAndApply(systemPrefix: newContent)
            lastError = backupError != nil ? L(host, .hostsErrorBackupFailed) : nil
        } catch {
            lastError = message(for: error)
            logger.error("System hosts edit failed: \(error)")
            needsLocalReload = true
        }
    }

    /// Destructive restore (UI must confirm): overwrite with first-run backup.
    func restoreFirstRunBackup() async {
        guard acceptsMutations else { return }
        // Wait for any in-flight composed apply to finish before overwriting.
        await applyTask?.value
        await waitForDirectOperationsToDrain()
        guard beginDirectOperation() else { return }
        defer { endDirectOperation() }

        guard let original = backup.originalContents() else {
            lastError = L(host, .hostsErrorNoBackup)
            return
        }
        do {
            let writer = makeWriter()
            let expected = try readLive()
            try await writer.write(original, replacing: expected)
            liveSnapshot = nil
            parsedLiveSnapshot = nil
            lastLiveSignature = nil
            for p in profiles { p.isActive = false }
            try? modelContainer?.mainContext.save()
            needsLocalReload = true
        } catch {
            lastError = String(describing: error)
            needsLocalReload = true
        }
    }

    // MARK: - Debounce / serialize

    /// Coalescing debounced entry-point for composed applies. All callers that
    /// go through the compose path use this instead of `applyAndPersist` directly.
    @discardableResult
    private func scheduleApply() async -> Bool {
        guard acceptsMutations else { return false }
        applyPending = true
        if applyTask == nil {
            applyTask = Task { @MainActor in
                defer {
                    self.applyTask = nil
                    self.reload()
                }
                do {
                    try await Task.sleep(for: self.debounceInterval)
                    try Task.checkCancellation()
                } catch {
                    self.applyPending = false
                    self.lastApplySucceeded = false
                    self.needsLocalReload = true
                    return
                }
                // Serial retry loop: pick up any toggle that arrived during the write.
                while self.applyPending && self.acceptsMutations && !Task.isCancelled {
                    await self.waitForDirectOperationsToDrain()
                    guard self.acceptsMutations, !Task.isCancelled else { break }
                    self.applyPending = false
                    self.lastApplySucceeded = await self.applyAndPersist()
                }
            }
        }
        await applyTask?.value
        return lastApplySucceeded
    }

    private func beginDirectOperation() -> Bool {
        guard acceptsMutations else { return false }
        activeDirectOperations += 1
        return true
    }

    private func endDirectOperation() {
        activeDirectOperations -= 1
        guard activeDirectOperations == 0 else { return }
        reload()
        let waiters = operationDrainWaiters
        operationDrainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForDirectOperationsToDrain() async {
        while activeDirectOperations > 0 {
            await withCheckedContinuation { continuation in
                operationDrainWaiters.append(continuation)
            }
        }
    }

    // MARK: - Apply

    /// Returns `true` when the compose+write+persist succeeded (including a no-op
    /// skip), `false` when the write failed and the context was rolled back.
    private func applyAndPersist() async -> Bool {
        // Capture backup error; a failed backup must not abort the write.
        var backupError: Error?
        do {
            try backup.ensureOriginalBackup()
        } catch {
            backupError = error
            logger.warning("Backup creation failed: \(error)")
        }

        do {
            try await composeAndApply(systemPrefix: nil)
            if let context = modelContainer?.mainContext, context.hasChanges {
                suppressingSaveNotification.withLock { $0 = true }
                defer { suppressingSaveNotification.withLock { $0 = false } }
                try? context.save()
            }
            // Surface backup warning instead of clearing error on success.
            if let _ = backupError {
                lastError = L(host, .hostsErrorBackupFailed)
            } else {
                lastError = nil
            }
            return true
        } catch {
            modelContainer?.mainContext.rollback()
            lastError = message(for: error)
            logger.error("Apply failed: \(error)")
            needsLocalReload = true
            return false
        }
    }

    /// Read `/etc/hosts` once, verify the fail-closed CAS baseline (`live == liveSnapshot`),
    /// compose the new file, and write it through the current writer. Skips the
    /// privileged write entirely when the composed content matches `live` so the
    /// user is never prompted for a no-op.
    private func composeAndApply(systemPrefix: String?) async throws {
        let live = try readLive()
        guard let liveSnapshot else { throw HostsManagerError.unsafeManagedBlock }
        guard live == liveSnapshot else { throw HostsManagerError.liveChanged }
        let parsed: HostsFile.Parsed
        if let systemPrefix {
            parsed = HostsFile.Parsed(prefix: systemPrefix, managed: nil, suffix: "")
        } else {
            parsed = HostsFile.parse(live)
        }
        let active = profiles
            .filter(\.isActive)
            .sorted { $0.displayOrder < $1.displayOrder }
            .map { (name: $0.name, content: $0.content) }
        let content = HostsFile.compose(parsed: parsed, activeProfiles: active)
        guard content != live else { return }
        let writer = makeWriter()
        try await writer.write(content, replacing: live)
        self.liveSnapshot = content
        let reparsed = HostsFile.parse(content)
        let nextSystemHosts = [reparsed.prefix, reparsed.suffix].filter { !$0.isEmpty }.joined(separator: "\n")
        if systemHosts != nextSystemHosts {
            systemHosts = nextSystemHosts
        }
        parsedLiveSnapshot = content
        lastLiveSignature = liveFileSignature?()
    }

    /// Read the live `/etc/hosts`, mapping any failure to `liveReadFailed` so
    /// compose/apply abort with a user-facing Chinese message instead of writing
    /// against a bogus empty baseline.
    private func readLive() throws -> String {
        do {
            return try readLiveHosts()
        } catch {
            logger.error("Reading /etc/hosts failed: \(error)")
            throw HostsManagerError.liveReadFailed
        }
    }

    /// Map known manager errors to localized UI text; everything else falls
    /// back to the writer's description.
    private func message(for error: Error) -> String {
        if let error = error as? HostsManagerError {
            switch error {
            case .liveReadFailed:
                return L(host, .hostsErrorLiveReadFailed)
            case .liveChanged:
                return L(host, .hostsErrorLiveChanged)
            case .unsafeManagedBlock:
                return L(host, .hostsErrorUnsafeManagedBlock)
            }
        }
        if error as? HostsWriterError == .liveChanged {
            return L(host, .hostsErrorLiveChanged)
        }
        if error as? HostsWriterError == .helperOutdated {
            return L(host, .hostsErrorHelperOutdated)
        }
        if error as? HostsWriterError == .helperApprovalRequired {
            return L(host, .hostsErrorHelperApprovalRequired)
        }
        return String(describing: error)
    }
}

private final class HostsContextSaveObserverToken: @unchecked Sendable {
    private let observer: NSObjectProtocol

    init(observer: NSObjectProtocol) {
        self.observer = observer
    }

    deinit {
        NotificationCenter.default.removeObserver(observer)
    }
}
