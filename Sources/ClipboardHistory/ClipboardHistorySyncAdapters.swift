import Foundation
import CryptoKit

/// Only external services are replaceable. Persistence and domain decisions stay
/// in ClipboardHistoryModule, including in two-device integration tests.
struct ClipboardSyncAccount: Codable, Equatable, Sendable {
    let container: String
    let environment: String
    let owner: String

    var identifier: String {
        let components = [container, environment, owner]
        let input = components.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(input.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

struct ClipboardSyncControl: Codable, Equatable, Sendable {
    let accountID: String
    let keyID: UUID
    let keyCheck: Data
    let epoch: UUID
    let phase: String
    /// Opaque adapter-owned system fields used for server compare-and-swap.
    let serverToken: Data?
}

enum ClipboardSyncRecordKind: String, Codable, Sendable {
    case tag
    case entry
    case fileBody
}

struct ClipboardSyncRemoteRecord: Codable, Equatable, Sendable {
    let recordID: String
    let operationID: UUID
    let epoch: UUID
    let keyID: UUID
    let kind: ClipboardSyncRecordKind
    let chunkCount: Int
    let encryptedByteCount: Int64
    let digest: Data
}

struct ClipboardSyncChanges: Sendable {
    let records: [ClipboardSyncRemoteRecord]
    let cursor: Data?
    let hasMore: Bool
}

struct ClipboardSyncUpload: Codable, Equatable, Sendable {
    let record: ClipboardSyncRemoteRecord
    /// Independently authenticated encrypted units, never plaintext CKAssets.
    let chunks: [Data]
}

enum ClipboardSyncPendingUpload: Sendable {
    case inline(ClipboardSyncUpload)
    case file(ClipboardSyncFileUpload)

    var record: ClipboardSyncRemoteRecord {
        switch self {
        case .inline(let value): value.record
        case .file(let value): value.record
        }
    }
}

struct ClipboardSyncCleanupPage: Sendable {
    let control: ClipboardSyncControl
    let cursor: Data?
    let deletedRecordCount: Int
    let hasMore: Bool
}

enum ClipboardSyncServiceError: Error, Equatable, Sendable {
    case accountUnavailable
    case accountChanged
    case capabilityUnavailable
    case keyLocked
    case keyUnavailable
    case accessDenied
    case network(retryAfter: TimeInterval?)
    case quota
    case localStorage
    case localFileAccessDenied
    case conflict
    case missingRemoteState
    case recordUnavailable
    case corruptData
    /// Account/control integrity cannot be isolated as a damaged file body.
    case corruptAuthority
    case unsupportedVersion
    case providerRejected
}

protocol ClipboardSyncTransport: Sendable {
    var supportsBatchedCommits: Bool { get }
    var supportsBatchedPurges: Bool { get }
    func account() async throws -> ClipboardSyncAccount
    func cachedAccount() async throws -> ClipboardSyncAccount
    func control(for account: ClipboardSyncAccount) async throws -> ClipboardSyncControl?
    /// Creates only when absent. On a competing initializer, returns the
    /// authoritative winner; never replaces an existing key identity.
    func createControl(
        _ candidate: ClipboardSyncControl, for account: ClipboardSyncAccount
    ) async throws -> ClipboardSyncControl
    /// Metadata discovery MUST exclude CKAsset fields. Download is separate.
    func changes(
        for account: ClipboardSyncAccount, control: ClipboardSyncControl, cursor: Data?
    ) async throws -> ClipboardSyncChanges
    func download(
        _ record: ClipboardSyncRemoteRecord, for account: ClipboardSyncAccount
    ) async throws -> [Data]
    func downloadMany(
        _ records: [ClipboardSyncRemoteRecord], for account: ClipboardSyncAccount
    ) async throws -> [String: Result<[Data], Error>]
    /// Commits immutable content and advances control in the same atomic custom
    /// zone CAS. Replay of the same operation/digest is success; another epoch
    /// or a stale control never permits an unconditional overwrite.
    func commit(
        _ upload: ClipboardSyncUpload,
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl
    func commitMany(
        _ uploads: [ClipboardSyncUpload],
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl
    func commitFile(
        _ upload: ClipboardSyncFileUpload, for account: ClipboardSyncAccount,
        control: ClipboardSyncControl,
        progress: @Sendable (Int64) async throws -> Void
    ) async throws -> ClipboardSyncControl
    func downloadFileSegment(
        _ record: ClipboardSyncRemoteRecord, index: Int, for account: ClipboardSyncAccount
    ) async throws -> Data
    func downloadFileSegments(
        _ record: ClipboardSyncRemoteRecord, indices: [Int], for account: ClipboardSyncAccount
    ) async throws -> [Int: Data]
    /// Removes a retired content operation and its chunks, with active control
    /// CAS on every bounded batch. Only authenticated domain receipts qualify.
    func purge(_ record: ClipboardSyncRemoteRecord, for account: ClipboardSyncAccount,
               control: ClipboardSyncControl) async throws -> ClipboardSyncControl
    /// Removes a bounded wave of retired content operations in two phases
    /// (all chunks before any manifest), with active control CAS on every batch.
    func purgeMany(
        _ records: [ClipboardSyncRemoteRecord],
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl
    func cancel() async
    /// Conditional phase transition on the permanent authority record.
    func transition(_ control: ClipboardSyncControl, to phase: String, epoch: UUID,
                    for account: ClipboardSyncAccount) async throws -> ClipboardSyncControl
    func rotateStoppedControl(_ control: ClipboardSyncControl, keyID: UUID, keyCheck: Data, epoch: UUID,
                              for account: ClipboardSyncAccount) async throws -> ClipboardSyncControl
    func clearPage(for account: ClipboardSyncAccount, control: ClipboardSyncControl,
                   cursor: Data?) async throws -> ClipboardSyncCleanupPage
}

extension ClipboardSyncTransport {
    var supportsBatchedCommits: Bool { false }
    var supportsBatchedPurges: Bool { false }

    func cachedAccount() async throws -> ClipboardSyncAccount {
        try await account()
    }

    func commitMany(
        _ uploads: [ClipboardSyncUpload],
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl {
        var current = control
        for upload in uploads {
            current = try await commit(upload, for: account, control: current)
        }
        return current
    }

    func downloadMany(
        _ records: [ClipboardSyncRemoteRecord], for account: ClipboardSyncAccount
    ) async throws -> [String: Result<[Data], Error>] {
        var results: [String: Result<[Data], Error>] = [:]
        results.reserveCapacity(records.count)
        for record in records {
            do {
                results[record.recordID] = .success(try await download(record, for: account))
            } catch ClipboardSyncServiceError.recordUnavailable {
                results[record.recordID] = .failure(ClipboardSyncServiceError.recordUnavailable)
            } catch ClipboardSyncServiceError.corruptData {
                results[record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
            }
        }
        return results
    }

    func downloadFileSegments(
        _ record: ClipboardSyncRemoteRecord, indices: [Int], for account: ClipboardSyncAccount
    ) async throws -> [Int: Data] {
        var results: [Int: Data] = [:]
        results.reserveCapacity(indices.count)
        for index in indices {
            results[index] = try await downloadFileSegment(record, index: index, for: account)
        }
        return results
    }

    func purge(_ record: ClipboardSyncRemoteRecord, for account: ClipboardSyncAccount,
               control: ClipboardSyncControl) async throws -> ClipboardSyncControl {
        throw ClipboardSyncServiceError.capabilityUnavailable
    }

    func purgeMany(
        _ records: [ClipboardSyncRemoteRecord],
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl {
        var current = control
        for record in records {
            current = try await purge(record, for: account, control: current)
        }
        return current
    }

    func transition(_ control: ClipboardSyncControl, to phase: String, epoch: UUID,
                    for account: ClipboardSyncAccount) async throws -> ClipboardSyncControl {
        throw ClipboardSyncServiceError.capabilityUnavailable
    }

    func rotateStoppedControl(_ control: ClipboardSyncControl, keyID: UUID, keyCheck: Data, epoch: UUID,
                              for account: ClipboardSyncAccount) async throws -> ClipboardSyncControl {
        throw ClipboardSyncServiceError.capabilityUnavailable
    }

    func clearPage(for account: ClipboardSyncAccount, control: ClipboardSyncControl,
                   cursor: Data?) async throws -> ClipboardSyncCleanupPage {
        throw ClipboardSyncServiceError.capabilityUnavailable
    }
}

protocol ClipboardSyncKeyStoring: Sendable {
    func load(account: ClipboardSyncAccount, keyID: UUID) async throws -> Data?
    /// Immutable UUID-scoped candidate. Existing unequal bytes must fail closed.
    func create(account: ClipboardSyncAccount, keyID: UUID, key: Data) async throws -> Data
}

struct ClipboardSyncServices: Sendable {
    let transport: any ClipboardSyncTransport
    let keys: any ClipboardSyncKeyStoring
    /// Nil uses explicit retry in isolated tests; production schedules retries.
    let pollingInterval: Duration?
}
