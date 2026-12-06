import CryptoKit
import Foundation
import GRDB

enum ClipboardSyncRecoveryKeyCodec {
    private static let version: UInt8 = 1
    private static let keyByteCount = 32
    private static let checksumByteCount = 2
    private static let payloadByteCount = 1 + keyByteCount + checksumByteCount
    private static let encodedCharacterCount = 56
    private static let groupLength = 4
    private static let prefix = "ANYDOOR"
    private static let prefixBytes = Array(prefix.utf8)
    private static let checksumDomain = Data("dev.bybee.AnyDoor.clipboard-sync-recovery-key".utf8)
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func encode(_ key: Data) throws -> String {
        guard key.count == keyByteCount else {
            throw ClipboardHistorySyncRecoveryKeyError.invalidFormat
        }
        var body = Data([version])
        body.append(key)
        var payload = body
        payload.append(checksum(for: body))
        var buffer: UInt32 = 0
        var bitsInBuffer = 0
        var encoded: [Character] = []
        encoded.reserveCapacity(encodedCharacterCount)
        for byte in payload {
            buffer = (buffer << 8) | UInt32(byte)
            bitsInBuffer += 8
            while bitsInBuffer >= 5 {
                bitsInBuffer -= 5
                let index = Int((buffer >> bitsInBuffer) & 0x1F)
                encoded.append(alphabet[index])
            }
            buffer &= (UInt32(1) << bitsInBuffer) - 1
        }
        guard bitsInBuffer == 0, encoded.count == encodedCharacterCount else {
            throw ClipboardHistorySyncRecoveryKeyError.invalidFormat
        }
        var groups: [String] = [prefix]
        groups.reserveCapacity(1 + encodedCharacterCount / groupLength)
        for start in stride(from: 0, to: encoded.count, by: groupLength) {
            groups.append(String(encoded[start..<(start + groupLength)]))
        }
        return groups.joined(separator: "-")
    }

    static func decode(_ rawKey: String) throws -> Data {
        var normalized: [UInt8] = []
        normalized.reserveCapacity(prefixBytes.count + encodedCharacterCount)
        for character in rawKey {
            if character.isWhitespace || character == "-" { continue }
            guard let ascii = character.asciiValue else {
                throw ClipboardHistorySyncRecoveryKeyError.invalidFormat
            }
            let upper = (ascii >= 97 && ascii <= 122) ? ascii - 32 : ascii
            normalized.append(upper)
        }
        if normalized.count == prefixBytes.count + encodedCharacterCount,
           normalized.starts(with: prefixBytes) {
            normalized.removeFirst(prefixBytes.count)
        }
        guard normalized.count == encodedCharacterCount else {
            throw ClipboardHistorySyncRecoveryKeyError.invalidFormat
        }
        var buffer: UInt32 = 0
        var bitsInBuffer = 0
        var payload = Data()
        payload.reserveCapacity(payloadByteCount)
        for ascii in normalized {
            guard let value = decodeValue(for: ascii) else {
                throw ClipboardHistorySyncRecoveryKeyError.invalidFormat
            }
            buffer = (buffer << 5) | UInt32(value)
            bitsInBuffer += 5
            if bitsInBuffer >= 8 {
                bitsInBuffer -= 8
                payload.append(UInt8((buffer >> bitsInBuffer) & 0xFF))
                buffer &= (UInt32(1) << bitsInBuffer) - 1
            }
        }
        guard bitsInBuffer == 0, payload.count == payloadByteCount else {
            throw ClipboardHistorySyncRecoveryKeyError.invalidFormat
        }
        let body = payload.prefix(1 + keyByteCount)
        let trailingChecksum = payload.suffix(checksumByteCount)
        guard trailingChecksum == checksum(for: body) else {
            throw ClipboardHistorySyncRecoveryKeyError.invalidFormat
        }
        guard payload[0] == version else {
            throw ClipboardHistorySyncRecoveryKeyError.unsupportedVersion
        }
        return Data(payload[1..<(1 + keyByteCount)])
    }

    private static func decodeValue(for ascii: UInt8) -> UInt8? {
        switch ascii {
        case 48, 79:
            return 0
        case 49, 73, 76:
            return 1
        case 50...57:
            return ascii - 48
        case 65...72:
            return ascii - 55
        case 74...75:
            return ascii - 56
        case 77...78:
            return ascii - 57
        case 80...84:
            return ascii - 58
        case 86...90:
            return ascii - 59
        default:
            return nil
        }
    }

    private static func checksum(for body: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: checksumDomain)
        hasher.update(data: body)
        return Data(hasher.finalize().prefix(checksumByteCount))
    }
}

extension ClipboardHistoryModule {
    public func exportSyncRecoveryKey() async throws -> String {
        do {
            guard let services = syncServices else {
                throw ClipboardHistorySyncRecoveryKeyError.capabilityUnavailable
            }
            guard availability == .ready else {
                throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
            }
            let store = storeEpoch
            let (account, control) = try exportableActiveControl()
            let loaded = try await services.keys.load(account: account, keyID: control.keyID)
            try Task.checkCancellation()
            guard store == storeEpoch, availability == .ready else {
                throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
            }
            guard try currentSyncAccountID() == account.identifier else {
                throw ClipboardHistorySyncRecoveryKeyError.accountChanged
            }
            guard let key = loaded,
                  key.count == 32,
                  ClipboardSyncCodec.check(key: key, account: account, keyID: control.keyID) == control.keyCheck else {
                throw ClipboardHistorySyncRecoveryKeyError.keyUnavailable
            }
            return try ClipboardSyncRecoveryKeyCodec.encode(key)
        } catch {
            throw mappedRecoveryKeyError(error)
        }
    }

    public func importSyncRecoveryKey(_ rawKey: String, waitForSync: Bool = true) async throws {
        let key = try ClipboardSyncRecoveryKeyCodec.decode(rawKey)
        do {
            guard let services = syncServices else {
                throw ClipboardHistorySyncRecoveryKeyError.capabilityUnavailable
            }
            guard availability == .ready else {
                throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
            }
            let preGeneration = syncGeneration
            let preStore = storeEpoch
            let (initialState, localTarget) = try importableWaitingState()
            guard try await services.transport.account() == initialState.account else {
                throw ClipboardHistorySyncRecoveryKeyError.accountChanged
            }
            guard let targetControl = try await observedSyncControl(
                for: initialState.account,
                generation: preGeneration,
                services: services
            ),
                  targetControl.accountID == initialState.account.identifier,
                  targetControl.phase == "active" || targetControl.phase == "stopped",
                  initialState.retiredEpochs?.contains(targetControl.epoch) != true,
                  targetControl.keyID == localTarget.keyID,
                  targetControl.keyCheck == localTarget.keyCheck else {
                throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
            }
            if let previous = initialState.control {
                guard previous.keyID == targetControl.keyID, previous.keyCheck == targetControl.keyCheck else {
                    throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
                }
            }
            guard preGeneration == syncGeneration, preStore == storeEpoch, availability == .ready else {
                throw CancellationError()
            }
            guard ClipboardSyncCodec.check(key: key, account: initialState.account, keyID: targetControl.keyID) == targetControl.keyCheck else {
                throw ClipboardHistorySyncRecoveryKeyError.wrongKey
            }
            let wasSuspended = syncSuspended
            let generation = await stopSyncTasks()
            let store = storeEpoch
            var completed = false
            defer {
                if !completed, generation == syncGeneration, store == storeEpoch {
                    syncSuspended = wasSuspended
                    if !wasSuspended { scheduleSync() }
                }
            }
            _ = try await writableDatabase()
            guard generation == syncGeneration, store == storeEpoch, availability == .ready else {
                throw CancellationError()
            }
            let (admittedState, admittedTarget) = try importableWaitingState()
            guard admittedState.account == initialState.account,
                  admittedTarget.keyID == targetControl.keyID,
                  admittedTarget.keyCheck == targetControl.keyCheck else {
                throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
            }
            guard try await services.transport.account() == admittedState.account else {
                throw ClipboardHistorySyncRecoveryKeyError.accountChanged
            }
            let persisted = try await services.keys.create(account: admittedState.account, keyID: targetControl.keyID, key: key)
            guard persisted == key else {
                throw ClipboardHistorySyncRecoveryKeyError.keyUnavailable
            }
            let verified = try await services.keys.load(account: admittedState.account, keyID: targetControl.keyID)
            guard verified == key else {
                throw ClipboardHistorySyncRecoveryKeyError.keyUnavailable
            }
            try await waitForWriteTurn()
            try Task.checkCancellation()
            guard generation == syncGeneration, store == storeEpoch, availability == .ready else {
                throw CancellationError()
            }
            guard try currentSyncAccountID() == admittedState.account.identifier else {
                throw ClipboardHistorySyncRecoveryKeyError.accountChanged
            }
            try syncWrite { database in
                var updated = try syncAccountState(admittedState.account, in: database)
                updated.observedWaitingControl = nil
                updated.verifiedKeyID = targetControl.keyID
                try saveSyncAccount(updated, in: database)
                try database.execute(sql: "UPDATE clipboard_sync_recovery SET phase = NULL, retry_not_before = NULL WHERE id = 1")
            }
            completed = true
            if wasSuspended {
                syncSuspended = true
                publishSyncStatus()
                return
            }
            setSyncPhase(.connecting)
            syncSuspended = false
            if waitForSync {
                await runSync(allowAccountBinding: false, explicitRetry: true)
            } else {
                scheduleImmediateSync(allowAccountBinding: false, explicitRetry: true)
            }
        } catch {
            throw mappedRecoveryKeyError(error)
        }
    }

    private func exportableActiveControl() throws -> (ClipboardSyncAccount, ClipboardSyncControl) {
        try requiredDatabase().read { database in
            let settings = try syncSettings(in: database)
            let recovery = try syncRecovery(in: database)
            let phase = syncPhase == .disabled ? recovery.phase ?? .connecting : syncPhase
            if phase == .failed(.accountChanged) {
                throw ClipboardHistorySyncRecoveryKeyError.accountChanged
            }
            guard let accountID = settings.accountID,
                  try cloudReset(in: database, accountID: accountID)?.status.isPending != true,
                  let data = try Data.fetchOne(database, sql: "SELECT state FROM clipboard_sync_accounts WHERE id = ?", arguments: [accountID]) else {
                throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
            }
            let state = try JSONDecoder().decode(ClipboardSyncAccountState.self, from: data)
            guard state.account.identifier == accountID,
                  state.missingControl != true,
                  state.recoverableReplacementControl == nil,
                  state.observedWaitingControl == nil,
                  let control = state.control,
                  control.accountID == accountID,
                  control.phase == "active" else {
                throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
            }
            return (state.account, control)
        }
    }

    private func importableWaitingState() throws -> (ClipboardSyncAccountState, ClipboardSyncControl) {
        try requiredDatabase().read { database in
            let settings = try syncSettings(in: database)
            let recovery = try syncRecovery(in: database)
            let phase = syncPhase == .disabled ? recovery.phase ?? .connecting : syncPhase
            if phase == .failed(.accountChanged) {
                throw ClipboardHistorySyncRecoveryKeyError.accountChanged
            }
            guard settings.enabled,
                  let accountID = settings.accountID,
                  try cloudReset(in: database, accountID: accountID)?.status.isPending != true,
                  let data = try Data.fetchOne(database, sql: "SELECT state FROM clipboard_sync_accounts WHERE id = ?", arguments: [accountID]) else {
                throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
            }
            let state = try JSONDecoder().decode(ClipboardSyncAccountState.self, from: data)
            let effectivePhase = (phase == .connecting && recovery.phase == .waitingForKey)
                ? ClipboardHistorySyncPhase.waitingForKey
                : phase
            guard state.account.identifier == accountID,
                  let waiting = state.importableWaitingControl(phase: effectivePhase) else {
                throw ClipboardHistorySyncRecoveryKeyError.operationUnavailable
            }
            return (state, waiting)
        }
    }

    private func mappedRecoveryKeyError(_ error: Error) -> Error {
        if error is CancellationError || error is ClipboardHistorySyncRecoveryKeyError {
            return error
        }
        guard let syncError = error as? ClipboardSyncServiceError else {
            return ClipboardHistorySyncRecoveryKeyError.operationUnavailable
        }
        switch syncError {
        case .keyLocked:
            return ClipboardHistorySyncRecoveryKeyError.keyLocked
        case .keyUnavailable, .corruptData, .corruptAuthority:
            return ClipboardHistorySyncRecoveryKeyError.keyUnavailable
        case .accessDenied:
            return ClipboardHistorySyncRecoveryKeyError.accessDenied
        case .capabilityUnavailable:
            return ClipboardHistorySyncRecoveryKeyError.capabilityUnavailable
        case .accountChanged, .accountUnavailable:
            return ClipboardHistorySyncRecoveryKeyError.accountChanged
        case .network, .conflict, .quota, .recordUnavailable:
            return ClipboardHistorySyncRecoveryKeyError.network
        case .missingRemoteState, .localStorage, .localFileAccessDenied, .unsupportedVersion, .providerRejected:
            return ClipboardHistorySyncRecoveryKeyError.operationUnavailable
        }
    }
}
