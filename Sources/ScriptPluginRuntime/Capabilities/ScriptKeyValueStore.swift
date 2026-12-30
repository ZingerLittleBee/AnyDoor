import Foundation
import os

/// A Script Plugin's private key-value store (ADR-0009 capability `store`).
///
/// Host-owned, persisted per plugin id *outside* SwiftData, machine-local, and
/// never entered into the backup snapshot. It survives Uninstall/reinstall and
/// runtime teardown, so a reinstalled plugin with the same id finds its data
/// (user story 4/5).
///
/// Off-`@MainActor` and thread-safe: in-memory reads and mutations run under an
/// internal unfair lock (zero main-actor hops, O(1) in-place dictionary updates),
/// while initial disk loading and coalesced atomic writes run on a dedicated
/// background serial queue. Call ``flush()`` / ``flushSync()`` on teardown,
/// unload, or app termination to persist pending writes immediately.
public final class FileScriptKeyValueStore: Sendable {
    /// Default coalescing window before an atomic disk flush runs.
    public static let defaultFlushDebounceInterval: TimeInterval = 0.075

    private struct State: Sendable {
        /// `false` until the initial disk read completes on `ioQueue`.
        var isLoaded = false
        var contents: [String: ScriptValue] = [:]
        /// Monotonically incremented on every mutation that changes `contents`.
        var generation: UInt64 = 0
        /// Highest `generation` durably written to `fileURL`.
        var flushedGeneration: UInt64 = 0
        /// Whether a debounced flush callback is currently scheduled on `ioQueue`.
        var flushScheduled = false
        /// Number of atomic disk writes performed by this instance.
        var diskWriteCount = 0
    }

    private let fileURL: URL
    private let debounceInterval: TimeInterval
    private let ioQueue: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The JSON file backing a plugin's store, `<directory>/<id>.json`.
    public static func fileURL(for id: ScriptPluginID, inDirectory directory: URL) -> URL {
        // Percent-encode the id so an author-namespaced id ("author.plugin")
        // maps to a safe single file name.
        let encoded = id.rawValue.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
            ?? id.rawValue
        return directory.appendingPathComponent("\(encoded).json")
    }

    public init(
        id: ScriptPluginID,
        directory: URL,
        flushDebounceInterval: TimeInterval = FileScriptKeyValueStore.defaultFlushDebounceInterval
    ) {
        self.fileURL = FileScriptKeyValueStore.fileURL(for: id, inDirectory: directory)
        self.debounceInterval = max(0, flushDebounceInterval)
        self.ioQueue = DispatchQueue(
            label: "dev.bybee.AnyDoor.script-store.\(id.rawValue)",
            qos: .utility
        )
    }

    deinit {
        // Every async block queued on `ioQueue` either captures `self` strongly
        // (keeping `self` alive until done) or has already finished before
        // `deinit` runs, so no concurrent I/O on `self` can be in flight here.
        persistDirtySnapshotIfNeeded(rescheduleIfDirty: false)
    }

    /// Number of atomic disk writes completed by this store instance.
    public var diskWriteCount: Int {
        state.withLock { $0.diskWriteCount }
    }

    public func get(_ key: String) async -> ScriptValue? {
        await ensureLoaded()
        return state.withLock { $0.contents[key] }
    }

    public func set(_ key: String, value: ScriptValue) async {
        await ensureLoaded()
        let shouldSchedule = state.withLock { s -> Bool in
            if s.contents[key] == value {
                return false
            }
            s.contents[key] = value
            s.generation &+= 1
            if !s.flushScheduled {
                s.flushScheduled = true
                return true
            }
            return false
        }
        if shouldSchedule {
            scheduleFlush()
        }
    }

    public func remove(_ key: String) async {
        await ensureLoaded()
        let shouldSchedule = state.withLock { s -> Bool in
            guard s.contents.removeValue(forKey: key) != nil else {
                return false
            }
            s.generation &+= 1
            if !s.flushScheduled {
                s.flushScheduled = true
                return true
            }
            return false
        }
        if shouldSchedule {
            scheduleFlush()
        }
    }

    public func keys() async -> [String] {
        await ensureLoaded()
        return state.withLock { Array($0.contents.keys) }
    }

    /// Immediately persist any coalesced in-memory mutations to disk off the
    /// main actor, awaiting completion of the atomic write.
    public func flush() async {
        let isDirty = state.withLock { $0.generation != $0.flushedGeneration }
        guard isDirty else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                self.persistDirtySnapshotIfNeeded(rescheduleIfDirty: false)
                continuation.resume()
            }
        }
    }

    /// Synchronously persist any dirty mutations to disk on the store's serial
    /// I/O queue (used for synchronous teardown / unload / app termination).
    /// Returns immediately without queue hops when no writes are pending.
    public func flushSync() {
        let isDirty = state.withLock { $0.generation != $0.flushedGeneration }
        guard isDirty else { return }
        ioQueue.sync {
            persistDirtySnapshotIfNeeded(rescheduleIfDirty: false)
        }
    }

    // MARK: - Persistence

    private func ensureLoaded() async {
        if state.withLock({ $0.isLoaded }) {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                self.loadFromDiskIfNeededOnIOQueue()
                continuation.resume()
            }
        }
    }

    private func loadFromDiskIfNeededOnIOQueue() {
        if state.withLock({ $0.isLoaded }) {
            return
        }
        let diskContents = Self.read(from: fileURL)
        state.withLock { s in
            if !s.isLoaded {
                s.contents = diskContents
                s.isLoaded = true
            }
        }
    }

    private func scheduleFlush() {
        ioQueue.asyncAfter(deadline: .now() + debounceInterval) { [weak self] in
            self?.performScheduledFlush()
        }
    }

    private func performScheduledFlush() {
        state.withLock { s in
            s.flushScheduled = false
        }
        persistDirtySnapshotIfNeeded(rescheduleIfDirty: true)
    }

    private func persistDirtySnapshotIfNeeded(rescheduleIfDirty: Bool) {
        while true {
            let work: (snapshot: [String: ScriptValue], targetGeneration: UInt64)? = state.withLock { s in
                if s.generation == s.flushedGeneration {
                    return nil
                }
                return (s.contents, s.generation)
            }
            guard let work else {
                return
            }

            let didWrite = Self.write(work.snapshot, to: fileURL)

            let needsFollowUp = state.withLock { s -> Bool in
                if didWrite {
                    s.flushedGeneration = work.targetGeneration
                    s.diskWriteCount += 1
                }
                if s.generation == s.flushedGeneration {
                    return false
                }
                if rescheduleIfDirty {
                    if !s.flushScheduled {
                        s.flushScheduled = true
                        return true
                    }
                    return false
                }
                return true
            }

            if !didWrite {
                return
            }

            if rescheduleIfDirty {
                if needsFollowUp {
                    scheduleFlush()
                }
                return
            }

            if !needsFollowUp {
                return
            }
        }
    }

    private static func read(from url: URL) -> [String: ScriptValue] {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            return [:]
        }
        return dict.mapValues(ScriptValue.init(foundationJSON:))
    }

    private static func write(_ contents: [String: ScriptValue], to fileURL: URL) -> Bool {
        let object = contents.mapValues(\.foundationJSON)
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object) else {
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
