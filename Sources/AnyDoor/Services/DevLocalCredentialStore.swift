import AppIdentity
import Foundation

final class DevLocalCredentialStore: @unchecked Sendable {
    static let shared = DevLocalCredentialStore()

    private let lock = NSLock()
    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport =
                FileManager.default.urls(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask
                ).first
                ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Application Support")
            self.fileURL = appSupport
                .appendingPathComponent(AppIdentity.current.bundleIdentifier, isDirectory: true)
                .appendingPathComponent("dev-credentials.json")
        }
    }

    func value(service: String, account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return readStorage()[service]?[account]
    }

    func setValue(_ value: String, service: String, account: String) {
        lock.lock()
        defer { lock.unlock() }
        var storage = readStorage()
        var entries = storage[service] ?? [:]
        entries[account] = value
        storage[service] = entries
        writeStorage(storage)
    }

    func deleteValue(service: String, account: String) {
        lock.lock()
        defer { lock.unlock() }
        var storage = readStorage()
        guard var entries = storage[service] else { return }
        entries.removeValue(forKey: account)
        if entries.isEmpty {
            storage.removeValue(forKey: service)
        } else {
            storage[service] = entries
        }
        writeStorage(storage)
    }

    private func readStorage() -> [String: [String: String]] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    private func writeStorage(_ storage: [String: [String: String]]) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(storage)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
        }
    }
}
