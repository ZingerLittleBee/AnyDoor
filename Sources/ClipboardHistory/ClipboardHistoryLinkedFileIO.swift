import CryptoKit
import Darwin
import Foundation

struct ClipboardLinkedFileProof: Sendable {
    let url: URL
    let bookmark: Data
    let identity: Data
    let digest: Data
    let byteCount: Int64
    let stamp: ClipboardLinkedFileStamp
    let observationSnapshot: ClipboardSyncFileSnapshot
    let nativeIdentity: ClipboardLinkedNativeIdentity?
    var treeWitness: ClipboardFileTree? = nil
}

struct ClipboardLinkedFileStamp: Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let permissions: mode_t
    let modified: timespec
    let changed: timespec

    init(_ status: stat) {
        device = status.st_dev; inode = status.st_ino; size = status.st_size
        permissions = status.st_mode & 0o666
        modified = status.st_mtimespec; changed = status.st_ctimespec
    }

    func matches(_ url: URL, includeMetadata: Bool = true) -> Bool {
        var current = stat()
        guard lstat(url.path, &current) == 0,
              current.st_dev == device, current.st_ino == inode, current.st_size == size,
              current.st_mtimespec.tv_sec == modified.tv_sec, current.st_mtimespec.tv_nsec == modified.tv_nsec else { return false }
        return !includeMetadata || (current.st_ctimespec.tv_sec == changed.tv_sec && current.st_ctimespec.tv_nsec == changed.tv_nsec)
    }

    func identifies(_ url: URL) -> Bool {
        var current = stat()
        return lstat(url.path, &current) == 0 && current.st_dev == device && current.st_ino == inode
    }
}

enum ClipboardLinkedFileIO {
    /// The input is already an authenticated complete version. This output is
    /// an ordinary, visible replacement beside the user's file, never a cache
    /// for unverified download bytes. Hash the bounded copy before publication.
    static func prepareReplacement(_ version: ClipboardSyncVerifiedFileVersion, at destination: URL) throws -> ClipboardLinkedFileProof {
        guard let digest = version.descriptor.contentDigest, let expectedBytes = version.descriptor.originalByteCount,
              expectedBytes >= 0 else { throw ClipboardSyncServiceError.corruptData }
        let source = try inspect(version.url, expectedIdentity: version.identity)
        guard source.digest == digest else { throw ClipboardSyncServiceError.corruptData }
        let url = destination.deletingLastPathComponent().appendingPathComponent(
            destination.lastPathComponent + " (AnyDoor update " + UUID().uuidString + ")")
        var keep = false
        defer { if !keep { removeTemporaryReplacement(at: url) } }
        if version.descriptor.bodyFormat == .treeSegmentsV1 {
            try FileManager.default.copyItem(at: version.url, to: url)
            let proof = try inspect(url)
            guard proof.digest == digest, proof.byteCount == expectedBytes else { throw ClipboardSyncServiceError.corruptData }
            keep = true
            return proof
        }
        let input = open(version.url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw ClipboardHistoryStorageError.fileOperationFailed(errno) }
        defer { close(input) }
        let output = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw ClipboardHistoryStorageError.fileOperationFailed(errno) }
        defer { close(output) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        var copied: Int64 = 0
        while copied < expectedBytes {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { read(input, $0.baseAddress, Int(min(Int64($0.count), expectedBytes - copied))) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw ClipboardHistoryStorageError.fileOperationFailed(errno) }
            guard count > 0 else { throw ClipboardSyncServiceError.corruptData }
            var written = 0
            while written < count {
                let amount = buffer.withUnsafeBytes { write(output, $0.baseAddress?.advanced(by: written), count - written) }
                if amount < 0, errno == EINTR { continue }
                guard amount > 0 else { throw ClipboardHistoryStorageError.fileOperationFailed(amount == 0 ? EIO : errno) }
                written += amount
            }
            copied += Int64(count)
        }
        var extra: UInt8 = 0
        guard read(input, &extra, 1) == 0 else { throw ClipboardSyncServiceError.corruptData }
        guard fsync(output) == 0 else { throw ClipboardHistoryStorageError.fileOperationFailed(errno) }
        let proof = try inspect(url)
        guard proof.digest == digest, proof.byteCount == version.descriptor.originalByteCount else {
            throw ClipboardSyncServiceError.corruptData
        }
        keep = true
        return proof
    }

    private static func removeTemporaryReplacement(at url: URL) {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return }
        if status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
            if status.st_mode & mode_t(S_IWUSR | S_IXUSR) != mode_t(S_IWUSR | S_IXUSR) {
                _ = chmod(url.path, (status.st_mode & mode_t(0o7777)) | mode_t(S_IWUSR | S_IXUSR))
            }
            if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) {
                for case let child as URL in enumerator {
                    var childStatus = stat()
                    guard lstat(child.path, &childStatus) == 0 else { continue }
                    if childStatus.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) {
                        enumerator.skipDescendants()
                        continue
                    }
                    if childStatus.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                       childStatus.st_mode & mode_t(S_IWUSR | S_IXUSR) != mode_t(S_IWUSR | S_IXUSR) {
                        _ = chmod(child.path, (childStatus.st_mode & mode_t(0o7777)) | mode_t(S_IWUSR | S_IXUSR))
                    }
                }
            }
        }
        try? FileManager.default.removeItem(at: url)
    }

    /// Exchange names atomically so the previous bytes survive until checked.
    /// A conflicting save is restored rather than discarded. The durable journal
    /// identifies both inodes if the process stops between exchange and commit.
    static func applyReplacement(_ replacement: ClipboardLinkedFileProof, to source: ClipboardLinkedLocationSource,
        faultInjector: ClipboardHistoryFaultInjector,
        authorize: @Sendable (_ mutation: @escaping @Sendable () throws -> Bool) throws -> Bool) throws -> ClipboardLinkedFileProof? {
        var error: NSError?
        var result: Result<ClipboardLinkedFileProof?, any Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: source.url, options: [], error: &error) { destination in
            result = Result {
                guard destination.resolvingSymlinksInPath() == source.url.resolvingSymlinksInPath() else {
                    throw ClipboardHistoryStorageError.fileOperationFailed(ESTALE)
                }
                let before = try inspectCoordinated(destination, expectedIdentity: source.identity)
                guard before.digest == source.baseDigest else { return nil }
                var candidate = try inspectCoordinated(replacement.url, expectedIdentity: replacement.identity)
                guard candidate.digest == replacement.digest else { throw ClipboardSyncServiceError.corruptData }
                if before.treeWitness == nil, candidate.treeWitness == nil,
                   candidate.stamp.permissions != before.stamp.permissions {
                    // Raw versions carry bytes, not portable tree metadata.
                    // Retain only the proven destination's ordinary read/write
                    // bits, without importing ownership, ACLs or execute rights.
                    let file = open(replacement.url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                    guard file >= 0 else { throw ClipboardHistoryStorageError.fileOperationFailed(errno) }
                    defer { close(file) }
                    var status = stat()
                    guard fstat(file, &status) == 0 else { throw ClipboardHistoryStorageError.fileOperationFailed(errno) }
                    guard status.st_dev == candidate.stamp.device, status.st_ino == candidate.stamp.inode,
                          candidate.stamp.matches(replacement.url) else { throw ClipboardHistoryStorageError.fileOperationFailed(ESTALE) }
                    guard fchmod(file, before.stamp.permissions) == 0, fsync(file) == 0 else {
                        throw ClipboardHistoryStorageError.fileOperationFailed(errno)
                    }
                    candidate = try inspectCoordinated(replacement.url, expectedIdentity: replacement.identity)
                    guard candidate.digest == replacement.digest else { throw ClipboardSyncServiceError.corruptData }
                }
                let prepared = candidate
                try Task.checkCancellation()
                try faultInjector.check(.linkedFileBeforeReplacement)
                // The durable journal owns both roots before this call. Long
                // tree/attribute reads never hold the mutation gate or main DB.
                do { try before.treeWitness?.verify(); try prepared.treeWitness?.verify() }
                catch { return nil }
                let exchanged = try authorize {
                    guard before.stamp.matches(destination), prepared.stamp.matches(replacement.url) else { return false }
                    guard renamex_np(destination.path, replacement.url.path, UInt32(RENAME_SWAP)) == 0 else {
                        throw ClipboardHistoryStorageError.fileOperationFailed(errno)
                    }
                    return true
                }
                guard exchanged else { return nil }
                try faultInjector.check(.linkedFileAfterNameExchange)
                var oldUnchanged = before.stamp.matches(replacement.url, includeMetadata: false)
                do { try before.treeWitness?.verify(at: replacement.url, afterExchange: true) }
                catch { oldUnchanged = false }
                if !oldUnchanged {
                    // If either side changed, cancellation/revocation or a failed
                    // rollback leaves the journal and both visible roots intact.
                    guard prepared.stamp.matches(destination, includeMetadata: false) else { throw ClipboardHistoryStorageError.fileOperationFailed(ESTALE) }
                    let candidateStamp = try prepared.treeWitness?.verify(at: destination, afterExchange: true)
                    let rolledBack = try authorize {
                        guard before.stamp.identifies(replacement.url),
                              prepared.stamp.matches(destination, includeMetadata: false) else { return false }
                        if let candidateStamp {
                            var current = stat()
                            guard lstat(destination.path, &current) == 0,
                                  ClipboardSyncFileSnapshot(current) == candidateStamp else { return false }
                        }
                        guard renamex_np(destination.path, replacement.url.path, UInt32(RENAME_SWAP)) == 0 else {
                            throw ClipboardHistoryStorageError.fileOperationFailed(errno)
                        }
                        return true
                    }
                    guard rolledBack else { throw ClipboardHistoryStorageError.fileOperationFailed(ESTALE) }
                    try prepared.treeWitness?.verify(at: replacement.url, afterExchange: true)
                    return nil
                }
                return try inspectCoordinated(destination, expectedIdentity: replacement.identity)
            }
        }
        if let error { throw error }
        guard let result else { throw ClipboardHistoryModuleError.operationUnavailable }
        return try result.get()
    }

    /// Hashes an ordinary file in bounded memory without making a plaintext
    /// snapshot. The transfer owner freezes the body separately for publication.
    static func inspect(_ url: URL, expectedIdentity: Data? = nil) throws -> ClipboardLinkedFileProof {
        guard url.isFileURL else { throw ClipboardHistoryModuleError.invalidFileAssociation }
        var coordinationError: NSError?
        var result: Result<ClipboardLinkedFileProof, any Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            result = Result { try inspectCoordinated(coordinatedURL, expectedIdentity: expectedIdentity) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw ClipboardHistoryModuleError.invalidFileAssociation }
        return try result.get()
    }

    private static func inspectCoordinated(_ coordinatedURL: URL, expectedIdentity: Data?) throws -> ClipboardLinkedFileProof {
        // URL resource values may cache the inode sampled before an exchange.
        // A new URL must prove the current path, including its new bookmark.
        var url = URL(fileURLWithPath: coordinatedURL.path)
        url.removeAllCachedResourceValues()
        let file = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard file >= 0 else { throw ClipboardHistoryStorageError.fileOperationFailed(errno) }
        defer { close(file) }
        var before = stat()
        guard fstat(file, &before) == 0,
              [mode_t(S_IFREG), mode_t(S_IFDIR)].contains(before.st_mode & mode_t(S_IFMT)), before.st_size >= 0 else {
            throw ClipboardHistoryModuleError.invalidFileAssociation
        }
        let nativeIdentity = try ClipboardLinkedNativeIdentity.read(url, status: before)
        let values = try url.resourceValues(forKeys: [.fileResourceIdentifierKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, let identifier = values.fileResourceIdentifier as? NSObject else {
            throw ClipboardHistoryModuleError.invalidFileAssociation
        }
        if let expectedIdentity {
            let expected = try NSKeyedUnarchiver.unarchivedObject(
                ofClasses: [NSObject.self, NSData.self, NSString.self, NSNumber.self], from: expectedIdentity
            ) as? NSObject
            guard identifier.isEqual(expected) else { throw ClipboardHistoryStorageError.fileOperationFailed(ESTALE) }
        }
        var hasher = SHA256()
        var offset: Int64 = 0
        let treeWitness = try ClipboardFileTree.needsEncoding(url) ? ClipboardFileTree(url) : nil
        let tree = try treeWitness?.stream { _ in }
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while tree == nil && offset < before.st_size {
            try Task.checkCancellation()
            let readCount = buffer.withUnsafeMutableBytes {
                pread(file, $0.baseAddress, Int(min(Int64($0.count), before.st_size - offset)), off_t(offset))
            }
            if readCount < 0, errno == EINTR { continue }
            guard readCount > 0 else { throw ClipboardHistoryStorageError.fileOperationFailed(readCount == 0 ? ESTALE : errno) }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(readCount))) }
            offset += Int64(readCount)
        }
        var after = stat()
        var path = stat()
        guard fstat(file, &after) == 0, lstat(url.path, &path) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              path.st_dev == after.st_dev, path.st_ino == after.st_ino else {
            throw ClipboardHistoryStorageError.fileOperationFailed(ESTALE)
        }
        return ClipboardLinkedFileProof(url: url,
            bookmark: try url.bookmarkData(options: [], includingResourceValuesForKeys: [.fileResourceIdentifierKey], relativeTo: nil),
            identity: try NSKeyedArchiver.archivedData(withRootObject: identifier, requiringSecureCoding: true),
            digest: tree?.digest ?? Data(hasher.finalize()), byteCount: tree?.original ?? offset, stamp: ClipboardLinkedFileStamp(after),
            observationSnapshot: .init(after),
            nativeIdentity: nativeIdentity, treeWitness: treeWitness)
    }
}
