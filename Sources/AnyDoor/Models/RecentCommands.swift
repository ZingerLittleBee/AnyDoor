import Foundation
import PluginInterface

struct RecentCommands: Codable {
    static let capacity = PanelLayout.columns
    private static let defaultsKey = "panel.recentCommands"
    private static let halfLife: TimeInterval = 7 * 24 * 60 * 60

    private struct Usage: Codable {
        let score: Double
        let lastUsed: Date

        func score(at date: Date) -> Double {
            score * exp2(-max(0, date.timeIntervalSince(lastUsed)) / RecentCommands.halfLife)
        }
    }

    private var slots: [String] = []
    private var usage: [String: Usage] = [:]

    var items: [BuiltinItem] { slots.compactMap(BuiltinItem.init(rawValue:)) }

    static func load(from defaults: UserDefaults) -> RecentCommands {
        defaults.data(forKey: defaultsKey)
            .flatMap { try? JSONDecoder().decode(RecentCommands.self, from: $0) } ?? RecentCommands()
    }

    func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    mutating func recordUse(of item: BuiltinItem, at date: Date, available: Set<BuiltinItem>) {
        let key = item.rawValue
        usage[key] = Usage(score: score(of: key, at: date) + 1, lastUsed: date)
        guard !slots.contains(key) else { return }
        guard slots.count >= Self.capacity else {
            slots.append(key)
            return
        }
        let availableKeys = Set(available.map(\.rawValue))
        let weights = slots.map { availableKeys.contains($0) ? score(of: $0, at: date) : -1 }
        guard let index = weights.indices.min(by: { weights[$0] < weights[$1] }) else { return }
        slots[index] = key
    }

    private func score(of key: String, at date: Date) -> Double {
        usage[key]?.score(at: date) ?? 0
    }
}
