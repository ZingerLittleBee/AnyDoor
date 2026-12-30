import Foundation
import PluginInterface

/// Surfaces hosts profiles as command-palette root rows — the first
/// descriptor-based `PluginRowSource` (ADR-0007). A row's title is the
/// profile name; committing a row toggles that profile's activation, exactly
/// like the drill-in hosts options (no privileged-write confirmation).
/// Registered through the plugin's palette contributions on install.
@MainActor
final class HostProfileRowSource: PluginRowSource {
    static let sourceID = "hosts.profiles"

    let id = HostProfileRowSource.sourceID
    let sectionTitleKey = "commandPalette.section.hosts"

    private struct ProfileStamp: Equatable {
        let id: UUID
        let name: String
        let isActive: Bool
        let displayOrder: Double
        let updatedAt: Date
        let contentUTF8Count: Int
        let contentPrefixHash: Int
    }

    private struct CacheKey: Equatable {
        let reloadNonce: UInt64
        let localeID: String
        let stamps: [ProfileStamp]
    }

    private let profilesProvider: @MainActor () -> [HostProfile]
    private let reloadAction: @MainActor () -> Void
    private let setActive: @MainActor (HostProfile, Bool) async -> Void
    private let host: PluginHostContext?

    private var reloadNonce: UInt64 = 0
    private var revisionCounter: UInt64 = 0
    private var lastObservedKey: CacheKey?
    private var cachedRowsKey: CacheKey?
    private var cachedRows: [PluginRowDescriptor]?

    init(
        host: PluginHostContext? = nil,
        profiles: @escaping @MainActor () -> [HostProfile],
        reload: @escaping @MainActor () -> Void,
        setActive: @escaping @MainActor (HostProfile, Bool) async -> Void
    ) {
        self.host = host
        self.profilesProvider = profiles
        self.reloadAction = reload
        self.setActive = setActive
    }

    var rowsRevision: UInt64? {
        let key = makeCacheKey(for: profilesProvider())
        if lastObservedKey != key {
            lastObservedKey = key
            if cachedRowsKey != key {
                cachedRows = nil
                cachedRowsKey = nil
            }
            revisionCounter &+= 1
        }
        return revisionCounter
    }

    /// Re-fetch the profiles once at palette open so the root name search
    /// reflects the current set without a per-keystroke fetch.
    func reload() {
        reloadAction()
        reloadNonce &+= 1
        cachedRows = nil
        cachedRowsKey = nil
    }

    func rows() -> [PluginRowDescriptor] {
        let profiles = profilesProvider()
        let key = makeCacheKey(for: profiles)
        if let cachedRows, cachedRowsKey == key {
            return cachedRows
        }
        let built = buildRows(from: profiles)
        cachedRows = built
        cachedRowsKey = key
        if lastObservedKey != key {
            lastObservedKey = key
            revisionCounter &+= 1
        }
        return built
    }

    func performRow(id: String) async {
        guard let profileID = UUID(uuidString: id),
              let profile = profilesProvider().first(where: { $0.id == profileID })
        else { return }
        await setActive(profile, !profile.isActive)
    }

    private func makeCacheKey(for profiles: [HostProfile]) -> CacheKey {
        let localeID = host?.effectiveLocale.identifier ?? ""
        let stamps = profiles.map { profile in
            ProfileStamp(
                id: profile.id,
                name: profile.name,
                isActive: profile.isActive,
                displayOrder: profile.displayOrder,
                updatedAt: profile.updatedAt,
                contentUTF8Count: profile.content.utf8.count,
                contentPrefixHash: Self.prefixHash(of: profile.content)
            )
        }
        return CacheKey(reloadNonce: reloadNonce, localeID: localeID, stamps: stamps)
    }

    private func buildRows(from profiles: [HostProfile]) -> [PluginRowDescriptor] {
        let actionLabel = L(host, .commandPaletteActionToggle)
        let activeFallback = L(host, .commandPaletteHostsActive)
        return profiles
            .sorted { $0.displayOrder < $1.displayOrder }
            .map { profile in
                PluginRowDescriptor(
                    id: profile.id.uuidString,
                    title: profile.name,
                    subtitle: HostsPaletteOptions.contentSummary(for: profile.content)
                        ?? (profile.isActive ? activeFallback : nil),
                    symbol: profile.isActive ? "checkmark.circle.fill" : "circle",
                    actionLabel: actionLabel,
                    isChecked: profile.isActive,
                    commit: .stayOpen
                )
            }
    }

    /// O(1) hash over at most the first 64 UTF-8 bytes of profile content so
    /// multi-megabyte profiles are never scanned just to validate the row cache.
    private static func prefixHash(of content: String) -> Int {
        var hasher = Hasher()
        let utf8 = content.utf8
        var index = utf8.startIndex
        var remaining = 64
        while index < utf8.endIndex && remaining > 0 {
            hasher.combine(utf8[index])
            utf8.formIndex(after: &index)
            remaining -= 1
        }
        return hasher.finalize()
    }
}
