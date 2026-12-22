import Foundation
import Observation

@Observable @MainActor
final class LaunchdPinStore {
    nonisolated static let defaultsKey = "launchd.pinnedLabels"

    private let defaults: UserDefaults
    private(set) var pinnedLabels: [String] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        reload()
    }

    func reload() {
        let raw = defaults.stringArray(forKey: Self.defaultsKey) ?? []
        var seen = Set<String>()
        var normalized: [String] = []
        for label in raw {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            normalized.append(trimmed)
        }
        pinnedLabels = normalized
    }

    func isPinned(_ label: String) -> Bool {
        pinnedLabels.contains(label)
    }

    @discardableResult
    func togglePin(_ label: String) -> Bool {
        if isPinned(label) {
            unpin(label)
            return false
        } else {
            pin(label)
            return true
        }
    }

    func pin(_ label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !pinnedLabels.contains(trimmed) else { return }
        pinnedLabels.append(trimmed)
        persist()
    }

    func unpin(_ label: String) {
        guard let index = pinnedLabels.firstIndex(of: label) else { return }
        pinnedLabels.remove(at: index)
        persist()
    }

    private func persist() {
        defaults.set(pinnedLabels, forKey: Self.defaultsKey)
    }
}
