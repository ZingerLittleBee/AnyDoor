import Foundation
import Observation
import SwiftData

enum QuicklinkStoreError: Error, Equatable {
    case linkRequired
    case keywordAlreadyUsed
    case notConfigured
}

struct QuicklinkTemplateCandidate: Equatable {
    let id: UUID
    let title: String
    let keyword: String?
    let link: String
    let openWithBundleID: String?

    init(
        id: UUID,
        title: String,
        keyword: String?,
        link: String,
        openWithBundleID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.keyword = keyword
        self.link = link
        self.openWithBundleID = openWithBundleID
    }
}

@MainActor
@Observable
final class QuicklinkStore {
    static let shared = QuicklinkStore()

    @ObservationIgnored private var modelContext: ModelContext?
    @ObservationIgnored private let refreshHotkeys: @MainActor () -> Void

    private(set) var quicklinks: [Quicklink] = []
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var quicklinksByID: [UUID: Quicklink] = [:]
    @ObservationIgnored private var cachedPaletteEntries: [PanelEntry] = []
    @ObservationIgnored private var cachedTemplateCandidates: [QuicklinkTemplateCandidate] = []

    init(
        modelContext: ModelContext? = nil,
        refreshHotkeys: @escaping @MainActor () -> Void = { HotkeyCoordinator.shared.refresh() }
    ) {
        self.modelContext = modelContext
        self.refreshHotkeys = refreshHotkeys
        rebuild()
    }

    func bootstrap(modelContainer: ModelContainer) {
        modelContext = modelContainer.mainContext
        rebuild()
    }

    func rebuild() {
        guard let modelContext else {
            quicklinks = []
            quicklinksByID = [:]
            cachedPaletteEntries = []
            cachedTemplateCandidates = []
            revision &+= 1
            return
        }
        let descriptor = FetchDescriptor<Quicklink>(
            sortBy: [
                SortDescriptor(\.displayOrder),
                SortDescriptor(\.createdAt),
            ]
        )
        let fetched = (try? modelContext.fetch(descriptor)) ?? []
        quicklinks = fetched
        quicklinksByID = Dictionary(
            fetched.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        cachedPaletteEntries = buildPaletteEntries(from: fetched)
        cachedTemplateCandidates = buildTemplateCandidates(from: fetched)
        revision &+= 1
        QuicklinkIconProvider.invalidateNegativeCache()
    }

    func quicklink(id: UUID) -> Quicklink? {
        if let cached = quicklinksByID[id] {
            return cached
        }
        guard let modelContext else { return nil }
        let descriptor = FetchDescriptor<Quicklink>(predicate: #Predicate { $0.id == id })
        return try? modelContext.fetch(descriptor).first
    }

    @discardableResult
    func add(
        name: String,
        link: String,
        keyword: String? = nil,
        openWithBundleID: String? = nil,
        hotkey: HotkeyDescriptor? = nil,
        isVisible: Bool = true
    ) throws -> Quicklink {
        guard let modelContext else { throw QuicklinkStoreError.notConfigured }
        let sanitizedLink = try validate(link: link)
        let sanitizedKeyword = try validate(keyword: keyword, excluding: nil)
        let normalizedOpenWith = QuicklinkOpenWith.normalizedBundleID(openWithBundleID)
        let row = Quicklink(
            name: name,
            keyword: sanitizedKeyword,
            link: sanitizedLink,
            openWithBundleID: normalizedOpenWith,
            keyCode: hotkey?.keyCode,
            modifierFlags: hotkey?.modifierFlags,
            isVisible: isVisible,
            displayOrder: nextDisplayOrder()
        )
        modelContext.insert(row)
        try saveRebuildRefresh()
        return row
    }

    func update(
        id: UUID,
        name: String,
        link: String,
        keyword: String? = nil,
        openWithBundleID: String? = nil,
        hotkey: HotkeyDescriptor?,
        isVisible: Bool
    ) throws {
        guard let row = quicklink(id: id) else { return }
        let sanitizedLink = try validate(link: link)
        let sanitizedKeyword = try validate(keyword: keyword, excluding: id)
        let normalizedOpenWith = QuicklinkOpenWith.normalizedBundleID(openWithBundleID)
        row.name = name
        row.keyword = sanitizedKeyword
        row.link = sanitizedLink
        row.openWithBundleID = normalizedOpenWith
        row.hotkeyDescriptor = hotkey
        row.isVisible = isVisible
        try saveRebuildRefresh()
    }

    func delete(id: UUID) {
        guard let row = quicklink(id: id), let modelContext else { return }
        modelContext.delete(row)
        try? saveRebuildRefresh()
    }

    func clearHotkey(id: UUID) {
        guard let row = quicklink(id: id) else { return }
        row.hotkeyDescriptor = nil
        try? saveRebuildRefresh()
    }

    func reorder(by newOrder: [UUID]) {
        var order: Double = 100
        for id in newOrder {
            guard let row = quicklink(id: id) else { continue }
            row.displayOrder = order
            order += 100
        }
        try? saveRebuildRefresh()
    }

    func paletteEntries() -> [PanelEntry] {
        cachedPaletteEntries
    }

    func templateCandidates() -> [QuicklinkTemplateCandidate] {
        cachedTemplateCandidates
    }

    private func buildPaletteEntries(from rows: [Quicklink]) -> [PanelEntry] {
        rows.compactMap { row -> PanelEntry? in
            guard row.isVisible else { return nil }
            let isTemplate = QuicklinkDestination.isSearchTemplate(link: row.link)
            let source: PanelEntry.Source = isTemplate
                ? .quicklinkTemplate(id: row.id)
                : .quicklink(id: row.id)
            return PanelEntry(
                id: PanelEntry.id(for: source),
                source: source,
                displayOrder: row.displayOrder,
                isVisible: row.isVisible,
                hotkey: row.hotkeyDescriptor,
                title: row.displayName,
                subtitle: row.link,
                searchAliases: paletteSearchAliases(for: row),
                symbol: "link",
                quicklinkIcon: QuicklinkIconRequest(
                    link: row.link,
                    openWithBundleID: row.openWithBundleID
                ),
                kind: .action,
                toggleState: nil,
                permission: .notRequired
            )
        }
    }

    private func buildTemplateCandidates(from rows: [Quicklink]) -> [QuicklinkTemplateCandidate] {
        rows.compactMap { row -> QuicklinkTemplateCandidate? in
            guard row.isVisible,
                  QuicklinkDestination.isSearchTemplate(link: row.link) else { return nil }
            return QuicklinkTemplateCandidate(
                id: row.id,
                title: row.displayName,
                keyword: normalizedKeyword(for: row),
                link: row.link,
                openWithBundleID: row.openWithBundleID
            )
        }
    }

    private func validate(link: String) throws -> String {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw QuicklinkStoreError.linkRequired }
        return trimmed
    }

    private func validate(keyword: String?, excluding excludedID: UUID?) throws -> String? {
        let trimmed = keyword?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        let duplicate = quicklinks.contains { row in
            if let excludedID, row.id == excludedID { return false }
            guard let existing = row.keyword?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !existing.isEmpty else { return false }
            return existing.compare(trimmed, options: [.caseInsensitive]) == .orderedSame
        }
        guard !duplicate else { throw QuicklinkStoreError.keywordAlreadyUsed }
        return trimmed
    }

    private func paletteSearchAliases(for row: Quicklink) -> [String] {
        normalizedKeyword(for: row).map { [$0] } ?? []
    }

    private func normalizedKeyword(for row: Quicklink) -> String? {
        guard let keyword = row.keyword?.trimmingCharacters(in: .whitespacesAndNewlines),
              !keyword.isEmpty else { return nil }
        return keyword
    }

    private func nextDisplayOrder() -> Double {
        (quicklinks.map(\.displayOrder).max() ?? 0) + 100
    }

    private func saveRebuildRefresh() throws {
        try modelContext?.save()
        rebuild()
        refreshHotkeys()
        NotificationCenter.default.post(name: .portableConfigDidChange, object: nil)
    }
}
