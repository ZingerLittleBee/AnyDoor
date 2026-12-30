import SwiftUI
import AppKit
import PluginInterface

/// One labelled group of rows in the command palette.
struct CommandPaletteSection: Identifiable, Equatable {
    /// Raw string-catalog key for the header. Raw (not `L10n.Key`) because
    /// plugin row sources declare their section title as a catalog key
    /// string; Core sections keep the typed convenience initializer.
    let titleKey: String
    let entries: [PanelEntry]
    var id: String { titleKey }

    init(titleKey: L10n.Key, entries: [PanelEntry]) {
        self.init(rawTitleKey: titleKey.rawValue, entries: entries)
    }

    init(rawTitleKey: String, entries: [PanelEntry]) {
        self.titleKey = rawTitleKey
        self.entries = entries
    }
}

/// Mutable state shared between the SwiftUI command palette view and the
/// AppKit window controller. Mirrors `SpotlightPickerState`, with the
/// addition of sectioned grouping (Raycast-style).
@MainActor
@Observable
final class CommandPaletteState {
    var query: String = ""
    var selectedIndex: Int = 0

    /// A pushed markdown Detail's presentation state. The raw markdown is held
    /// here; the view parses it with the system markdown parser (no third-party
    /// renderer). Loading and failure are first-class so a slow or broken
    /// `detail()` degrades visibly instead of hanging the palette.
    enum DetailState: Equatable {
        case loading(title: String)
        case loaded(title: String, markdown: String)
        case failed(title: String, message: String)

        var title: String {
            switch self {
            case .loading(let title), .loaded(let title, _), .failed(let title, _):
                return title
            }
        }
    }

    /// A pushed markdown Detail level. Carries the owning source + row id so
    /// the host can request further chunks, the presentation state, and the
    /// pagination cursor the source's last chunk offered (user scrolls to the
    /// bottom → the host fetches the next chunk and appends it).
    struct DetailLevel: Equatable {
        let sourceKey: PluginRowSourceKey
        let rowID: String
        var content: DetailState
        /// Opaque source-defined cursor for the next chunk; nil = complete.
        var moreCursor: String?
        /// A load-more fetch is in flight — `beginDetailMore` refuses a second.
        var isFetchingMore: Bool = false
        /// The document's footer actions (empty = no action bar).
        var actions: [PluginRowDetailAction] = []
        /// Which document the pagination chain belongs to. A footer action
        /// rebuilds the whole document, so it bumps this; a chunk claimed
        /// against the previous document then fails its token check instead
        /// of appending old-chain pages to the rebuilt document. The
        /// navigation generation cannot cover this: an action rebuild is a
        /// content change, not a navigation change.
        var documentRevision: Int = 0
    }

    /// The content of a pushed second-level plugin list (a `.pushList` drill-in).
    /// Mirrors `DetailState`: loading while the plugin builds the rows, loaded
    /// with the rows, or failed with an inline message.
    enum ListContent: Equatable {
        case loading
        case loaded([PluginRowDescriptor])
        case failed(String)
    }

    /// A pushed second-level plugin list. Carries the owning source + list id so
    /// the host can build it, its title for the back header, and its current
    /// content. The rows are cached here, so returning from a Detail drilled out
    /// of the list restores them without a refetch.
    struct ListLevel: Equatable {
        let sourceKey: PluginRowSourceKey
        let listID: String
        let title: String
        var content: ListContent
        /// The source's pagination cursor for the next page, nil when complete.
        var moreCursor: String?
        /// A load-more fetch is in flight — `beginListMore` refuses a second.
        var isFetchingMore: Bool = false
    }

    /// A pushed options level. The option lookup and its pre-built entries
    /// travel with the level itself, so push/pop cannot leave stale option
    /// state behind in a side slot.
    struct OptionsLevel: Equatable {
        let parentTitle: String
        let parent: BuiltinItem?
        let optionsByID: [String: CommandPaletteOption]
        let entries: [PanelEntry]
        let footerEntries: [PanelEntry]

        init(parentTitle: String, parent: BuiltinItem?, options: [CommandPaletteOption]) {
            self.parentTitle = parentTitle
            self.parent = parent
            self.optionsByID = Dictionary(uniqueKeysWithValues: options.map { ($0.id, $0) })
            let allEntries = options.enumerated().map { index, option in
                PanelEntry.paletteRow(
                    source: .paletteOption(id: option.id),
                    displayOrder: Double(index),
                    title: option.title,
                    subtitle: option.subtitle,
                    symbol: option.symbol
                )
            }
            self.entries = zip(options, allEntries).compactMap { option, entry in
                option.footerShortcut == nil ? entry : nil
            }
            self.footerEntries = zip(options, allEntries).compactMap { option, entry in
                option.footerShortcut != nil ? entry : nil
            }
        }

        /// Options carry `@MainActor` perform closures, so equality compares
        /// their presentation, including state changes on otherwise identical rows.
        static func == (lhs: OptionsLevel, rhs: OptionsLevel) -> Bool {
            lhs.parentTitle == rhs.parentTitle && lhs.parent == rhs.parent && lhs.entries == rhs.entries
                && lhs.footerEntries == rhs.footerEntries
                && lhs.optionsByID.allSatisfy { id, option in
                    guard let other = rhs.optionsByID[id] else { return false }
                    return option.isChecked == other.isChecked && option.role == other.role
                        && option.actionLabel == other.actionLabel && option.staysOpen == other.staysOpen
                        && option.footerShortcut == other.footerShortcut
                        && option.confirmation == other.confirmation
                }
        }
    }

    struct CustomPageLevel: Equatable {
        let parent: BuiltinItem
        let route: String?
        let token: UUID
        let page: PluginPalettePage

        init(parent: BuiltinItem, route: String?, token: UUID = UUID(), page: PluginPalettePage) {
            self.parent = parent
            self.route = route
            self.token = token
            self.page = page
        }

        static func == (lhs: CustomPageLevel, rhs: CustomPageLevel) -> Bool {
            lhs.parent == rhs.parent && lhs.route == rhs.route && lhs.token == rhs.token
        }
    }

    enum Level: Equatable {
        case root
        case options(OptionsLevel)
        case argumentInput(quicklinkID: UUID, title: String, link: String, openWithBundleID: String?, badge: String)
        case pluginArgumentInput(sourceKey: PluginRowSourceKey, rowID: String, title: String, badge: String)
        case detail(DetailLevel)
        case list(ListLevel)
        case customPage(CustomPageLevel)
    }

    private(set) var level: Level = .root
    /// One suspended navigation position: the level plus the search text the
    /// user had typed there when drilling in, so popping back restores the
    /// query (e.g. a root search survives a Detail round trip) instead of
    /// clearing it.
    private struct NavigationFrame {
        let level: Level
        let query: String
    }

    /// Frames below the current level, innermost last. Only `.root` and `.list`
    /// frames are ever pushed (options/argument/detail are navigation leaves),
    /// so restoring a frame yields a fully self-contained level. `popToRoot`
    /// clears the whole stack.
    private var navigationStack: [NavigationFrame] = []

    var isAtRoot: Bool { level == .root }
    var isInDetail: Bool {
        if case .detail = level { return true }
        return false
    }
    var isInCustomPage: Bool {
        if case .customPage = level { return true }
        return false
    }
    var customPageLevel: CustomPageLevel? {
        if case .customPage(let pageLevel) = level { return pageLevel }
        return nil
    }
    var hidesRootSearchField: Bool {
        isInDetail || isInCustomPage
    }
    var listLevel: ListLevel? {
        if case .list(let listLevel) = level { return listLevel }
        return nil
    }
    var detailState: DetailState? {
        if case .detail(let detailLevel) = level { return detailLevel.content }
        return nil
    }

    /// The cursor whose sentinel the Detail view shows at the bottom of a
    /// loaded document, or nil when there is nothing more to load. Doubles as
    /// the sentinel's view identity, so each new cursor re-arms `onAppear`.
    var detailMoreCursor: String? {
        guard case .detail(let detailLevel) = level,
              case .loaded = detailLevel.content else { return nil }
        return detailLevel.moreCursor
    }

    /// The loaded Detail's footer actions, or empty when no bar should show
    /// (loading, failed, or a document that declared none).
    var detailActions: [PluginRowDetailAction] {
        guard case .detail(let detailLevel) = level,
              case .loaded = detailLevel.content else { return [] }
        return detailLevel.actions
    }
    var argumentInputTitle: String? {
        switch level {
        case .argumentInput(_, let title, _, _, _): return title
        case .pluginArgumentInput(_, _, let title, _): return title
        default: return nil
        }
    }

    /// The pill label shown in the search field while in argument-input mode —
    /// the Quicklink's keyword when known (what the user typed before Tab),
    /// otherwise its title. Nil at every other level.
    var argumentBadge: String? {
        switch level {
        case .argumentInput(_, _, _, _, let badge): return badge
        case .pluginArgumentInput(_, _, _, let badge): return badge
        default: return nil
        }
    }

    /// Push a second level built from `options`; resets the search + selection.
    func enterOptions(parentTitle: String, _ options: [CommandPaletteOption], parent: BuiltinItem? = nil) {
        push(.options(OptionsLevel(
            parentTitle: parentTitle,
            parent: parent,
            options: options
        )))
    }

    func enterCustomPage(parent: BuiltinItem, route: String?, page: PluginPalettePage) {
        push(.customPage(CustomPageLevel(parent: parent, route: route, page: page)))
    }

    func replaceCustomPage(parent: BuiltinItem, route: String?, page: PluginPalettePage) {
        level = .customPage(CustomPageLevel(parent: parent, route: route, page: page))
        activeDevToolScope = nil
        query = ""
        selectedIndex = 0
        navigationRevision += 1
    }

    /// Page actions remain available even when the query matches no list rows.
    var optionFooterEntries: [PanelEntry] {
        guard case .options(let options) = level else { return [] }
        return options.footerEntries
    }

    func optionFooterShortcut(
        characters: String?,
        modifiers: NSEvent.ModifierFlags,
        isComposing: Bool
    ) -> PanelEntry? {
        guard !isConfirming, !isComposing,
              modifiers.intersection([.command, .option, .control, .shift]) == .command,
              let characters else { return nil }
        return optionFooterEntries.first { entry in
            guard case .paletteOption(let id) = entry.source else { return false }
            return option(id: id)?.footerShortcut?.lowercased() == characters.lowercased()
        }
    }

    /// Refresh from the action's resulting state, including a failed toggle's
    /// rollback. Never replace a level the user navigated to while it was running.
    func performOptionKeepingOpen(id: String, extensions: CommandPaletteExtensions = .shared) async {
        guard case .options(let current) = level,
              let option = current.optionsByID[id], option.staysOpen else { return }
        let generation = navigationRevision
        await option.perform()
        guard navigationRevision == generation, let parent = current.parent,
              let options = await extensions.options(for: parent),
              navigationRevision == generation else { return }
        updateOptions(options, selectedID: commitSelection()?.id, generation: generation)
    }

    /// Replace options with fresh actions without losing the current search or
    /// selection. A missing parent capability returns to the root instead of
    /// leaving obsolete actions available. Late results cannot replace a new page.
    func updateOptions(_ options: [CommandPaletteOption]?, selectedID: String?, generation: Int) {
        guard generation == navigationRevision, case .options(let current) = level else { return }
        guard let options else {
            popToRoot()
            return
        }
        let parent = current.parent
        level = .options(OptionsLevel(parentTitle: current.parentTitle, parent: parent, options: options))
        selectedIndex = selectedID.flatMap { id in flatEntries.firstIndex { $0.id == id } }
            ?? min(selectedIndex, max(0, flatEntries.count - 1))
    }

    /// Push argument-input mode for a Search Template Quicklink. `keyword`, when
    /// present, becomes the search-field badge (so a Tab-absorbed keyword stays
    /// visible); otherwise the title is badged.
    func enterArgumentInput(
        quicklinkID: UUID,
        title: String,
        link: String,
        openWithBundleID: String? = nil,
        keyword: String? = nil
    ) {
        let trimmedKeyword = keyword?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        push(.argumentInput(
            quicklinkID: quicklinkID,
            title: title,
            link: link,
            openWithBundleID: openWithBundleID,
            badge: trimmedKeyword.isEmpty ? title : trimmedKeyword
        ))
    }

    /// Push Argument input for a plugin row: the entered text is later passed to
    /// the row's plugin action. Mirrors `enterArgumentInput` for Quicklinks.
    func enterPluginArgumentInput(sourceKey: PluginRowSourceKey, rowID: String, title: String) {
        push(.pluginArgumentInput(sourceKey: sourceKey, rowID: rowID, title: title, badge: title))
    }

    /// Push a markdown Detail level in its loading state and return the
    /// generation token identifying this drill-in. The window controller passes
    /// that token back to `updateDetail` when the markdown resolves. The source
    /// key and row id travel with the level so a later load-more request knows
    /// whom to ask without any controller-held side state.
    @discardableResult
    func enterDetail(sourceKey: PluginRowSourceKey, rowID: String, title: String) -> Int {
        push(.detail(DetailLevel(
            sourceKey: sourceKey, rowID: rowID, content: .loading(title: title))))
        return navigationRevision
    }

    /// Push a searchable second-level plugin list in its loading state and return
    /// the generation token identifying this drill-in. The window controller
    /// passes that token back to `updateList` when the rows resolve.
    @discardableResult
    func enterList(sourceKey: PluginRowSourceKey, listID: String, title: String) -> Int {
        push(.list(ListLevel(sourceKey: sourceKey, listID: listID, title: title, content: .loading)))
        return navigationRevision
    }

    /// Replace the pushed list's content once its rows resolve (or fail). A no-op
    /// unless the same drill-in is still the current level: a list that was
    /// popped, or superseded by a later drill-in, discards the stale result via
    /// the generation token. Mirrors `updateDetail`. `more` is the pagination
    /// cursor the loaded page offered (nil for a complete list and for failures).
    func updateList(_ content: ListContent, more: String? = nil, generation: Int) {
        guard case .list(var listLevel) = level, generation == navigationRevision else { return }
        listLevel.content = content
        listLevel.moreCursor = more
        listLevel.isFetchingMore = false
        level = .list(listLevel)
    }

    /// The cursor whose sentinel the pushed list shows below its last row, or
    /// nil when there is nothing more to load. Hidden while a second-level
    /// query is active: filtering is local to the loaded rows, and a sentinel
    /// under a filtered subset would auto-page through the whole source while
    /// the user is just searching what is already there. Doubles as the
    /// sentinel's view identity, so each new cursor re-arms `onAppear`.
    var listMoreCursor: String? {
        guard case .list(let listLevel) = level,
              case .loaded = listLevel.content,
              query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return listLevel.moreCursor
    }

    /// Claim the next list-page fetch: returns whom to ask and the cursor, or
    /// nil when there is nothing to fetch (not a loaded list, no cursor, or a
    /// fetch already in flight — the sentinel may fire more than once).
    /// Mirrors `beginDetailMore`.
    func beginListMore() -> (sourceKey: PluginRowSourceKey, listID: String, cursor: String, generation: Int)? {
        guard case .list(var listLevel) = level,
              case .loaded = listLevel.content,
              let cursor = listLevel.moreCursor,
              !listLevel.isFetchingMore else { return nil }
        listLevel.isFetchingMore = true
        level = .list(listLevel)
        return (listLevel.sourceKey, listLevel.listID, cursor, navigationRevision)
    }

    /// Append a fetched list page and adopt the page's own cursor (nil ends
    /// pagination). Generation-guarded like `updateList`. Rows whose id is
    /// already present are dropped: ids double as SwiftUI row identity, and a
    /// source whose pages overlap (a feed that shifted between fetches) must
    /// not produce duplicate-id rows.
    func appendListRows(_ rows: [PluginRowDescriptor], more: String?, generation: Int) {
        guard case .list(var listLevel) = level, generation == navigationRevision,
              case .loaded(let existing) = listLevel.content else { return }
        let seen = Set(existing.map(\.id))
        listLevel.content = .loaded(existing + rows.filter { !seen.contains($0.id) })
        listLevel.moreCursor = more
        listLevel.isFetchingMore = false
        level = .list(listLevel)
    }

    /// A list load-more fetch failed: stop paginating silently (the rows shown
    /// so far stay; a retry loop against a broken source would be noise).
    func failListMore(generation: Int) {
        guard case .list(var listLevel) = level, generation == navigationRevision else { return }
        listLevel.moreCursor = nil
        listLevel.isFetchingMore = false
        level = .list(listLevel)
    }

    /// Whether the pushed list is showing its failed state — exactly when the
    /// picker offers the retry affordance (and Return triggers it).
    var listRetryAvailable: Bool {
        if case .list(let listLevel) = level, case .failed = listLevel.content { return true }
        return false
    }

    /// Re-claim a failed list's initial load for a retry: put the level back
    /// into its loading state and return whom to ask. Nil unless the current
    /// level is a list showing its failed state, so a retry can neither
    /// interrupt a load in flight nor reload a healthy list. The result lands
    /// through `updateList` under the unchanged navigation generation (a retry
    /// is a content refresh, not a navigation change).
    func retryList() -> (sourceKey: PluginRowSourceKey, listID: String, generation: Int)? {
        guard case .list(var listLevel) = level,
              case .failed = listLevel.content else { return nil }
        listLevel.content = .loading
        listLevel.moreCursor = nil
        listLevel.isFetchingMore = false
        level = .list(listLevel)
        return (listLevel.sourceKey, listLevel.listID, navigationRevision)
    }

    /// Replace the Detail presentation state once its markdown resolves (or
    /// fails). A no-op unless the same drill-in is still open: a Detail that was
    /// dismissed, or superseded by a later drill-in, discards the stale result
    /// via the generation token. `more` is the pagination cursor the loaded
    /// chunk offered (nil for a complete document and for failures).
    func updateDetail(
        _ state: DetailState,
        more: String? = nil,
        actions: [PluginRowDetailAction] = [],
        generation: Int
    ) {
        guard case .detail(var detailLevel) = level, generation == navigationRevision else { return }
        detailLevel.content = state
        detailLevel.moreCursor = more
        detailLevel.isFetchingMore = false
        detailLevel.actions = actions
        level = .detail(detailLevel)
    }

    /// Claim a footer-action run: put the Detail back into its loading state
    /// (the action rebuilds the whole document) and return whom to ask. Nil
    /// when no loaded Detail is showing — a second press while the first is
    /// rebuilding finds `.loading` content and is refused. The result lands
    /// through `updateDetail` under the same generation token. Bumping the
    /// document revision orphans any chunk fetch still in flight for the
    /// previous document (see `DetailLevel.documentRevision`).
    func beginDetailAction() -> (sourceKey: PluginRowSourceKey, rowID: String, generation: Int)? {
        guard case .detail(var detailLevel) = level,
              case .loaded(let title, _) = detailLevel.content else { return nil }
        detailLevel.content = .loading(title: title)
        detailLevel.moreCursor = nil
        detailLevel.isFetchingMore = false
        detailLevel.actions = []
        detailLevel.documentRevision += 1
        level = .detail(detailLevel)
        return (detailLevel.sourceKey, detailLevel.rowID, navigationRevision)
    }

    /// Claim the next Detail chunk fetch: returns whom to ask, the cursor, and
    /// the tokens the append must present — the navigation generation (this
    /// drill-in) plus the document revision (this document within it). Nil
    /// when there is nothing to fetch (not a loaded Detail, no cursor, or a
    /// fetch already in flight — the sentinel may fire more than once).
    func beginDetailMore() -> (sourceKey: PluginRowSourceKey, rowID: String, cursor: String, generation: Int, document: Int)? {
        guard case .detail(var detailLevel) = level,
              case .loaded = detailLevel.content,
              let cursor = detailLevel.moreCursor,
              !detailLevel.isFetchingMore else { return nil }
        detailLevel.isFetchingMore = true
        level = .detail(detailLevel)
        return (
            detailLevel.sourceKey, detailLevel.rowID, cursor,
            navigationRevision, detailLevel.documentRevision
        )
    }

    /// Append a fetched Detail chunk to the loaded document and adopt the
    /// chunk's own cursor (nil ends pagination). Guarded by the navigation
    /// generation (like `updateDetail`) and the document revision, so a chunk
    /// that was in flight when a footer action rebuilt the document is
    /// dropped instead of splicing old-chain pages (and their cursor) into
    /// the new document. An empty chunk only advances the cursor, so a source
    /// whose last page came back empty terminates cleanly without junk
    /// separators in the rendered markdown.
    func appendDetailChunk(_ markdown: String, more: String?, generation: Int, document: Int) {
        guard case .detail(var detailLevel) = level, generation == navigationRevision,
              document == detailLevel.documentRevision,
              case .loaded(let title, let existing) = detailLevel.content else { return }
        let chunk = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        if !chunk.isEmpty {
            detailLevel.content = .loaded(title: title, markdown: existing + "\n\n" + chunk)
        }
        detailLevel.moreCursor = more
        detailLevel.isFetchingMore = false
        level = .detail(detailLevel)
    }

    /// A load-more fetch failed: stop paginating silently (the document shown
    /// so far stays; a retry loop against a broken source would be noise).
    /// Document-guarded like `appendDetailChunk`, so a stale chunk's failure
    /// cannot kill the rebuilt document's own pagination.
    func failDetailMore(generation: Int, document: Int) {
        guard case .detail(var detailLevel) = level, generation == navigationRevision,
              document == detailLevel.documentRevision else { return }
        detailLevel.moreCursor = nil
        detailLevel.isFetchingMore = false
        level = .detail(detailLevel)
    }

    /// Whether the Detail is showing its failed state — exactly when the
    /// picker offers the retry affordance (and Return triggers it).
    var detailRetryAvailable: Bool {
        if case .detail(let detailLevel) = level, case .failed = detailLevel.content { return true }
        return false
    }

    /// Re-claim a failed Detail's initial load for a retry: put the level back
    /// into its loading state and return whom to ask. Nil unless the current
    /// level is a Detail showing its failed state. Bumps the document revision
    /// like `beginDetailAction` — the retried load is a new document, so
    /// nothing claimed against the one that failed may splice into it. The
    /// result lands through `updateDetail` under the unchanged navigation
    /// generation (a retry is a content refresh, not a navigation change).
    func retryDetail() -> (sourceKey: PluginRowSourceKey, rowID: String, title: String, generation: Int)? {
        guard case .detail(var detailLevel) = level,
              case .failed(let title, _) = detailLevel.content else { return nil }
        detailLevel.content = .loading(title: title)
        detailLevel.moreCursor = nil
        detailLevel.isFetchingMore = false
        detailLevel.actions = []
        detailLevel.documentRevision += 1
        level = .detail(detailLevel)
        return (detailLevel.sourceKey, detailLevel.rowID, title, navigationRevision)
    }

    /// Return to the root level, clearing the whole navigation stack, the option
    /// state, search, and selection. Use this to discard an entire drill-in (e.g.
    /// a plugin uninstalled while its list/detail was open); `popLevel` steps back
    /// a single level instead.
    func popToRoot() {
        level = .root
        navigationStack = []
        activeDevToolScope = nil
        query = ""
        selectedIndex = 0
        navigationRevision += 1
    }

    /// Monotonic counter bumped on every navigation-position change (a push or a
    /// pop, not a content update). It serves two roles. The view watches it to
    /// re-anchor the overlaid AppKit search field after a level transition:
    /// adding or removing the back header shifts the field's SwiftUI slot, but
    /// the anchor's own `layout()` fires only when its own size changes, not
    /// when an ancestor moves it, so without this nudge the field would land one
    /// transition behind. And it is the generation token for async drill-ins
    /// (Detail / list): a slow result is accepted only while no navigation
    /// change has happened since the push that requested it, so drilling
    /// A → back → B can never let A's late result repopulate B.
    private(set) var navigationRevision = 0

    /// Enter a new navigation level: record the current frame, install the new
    /// level, clear the transient state every drill-in resets (dev-tool scope,
    /// query, selection), and bump the navigation revision. The one
    /// implementation of the drill-in ritual — a new level cannot forget part
    /// of it, and level content (option lookup, list rows, detail state)
    /// travels inside the enum payload rather than in side slots.
    private func push(_ newLevel: Level) {
        navigationStack.append(NavigationFrame(level: level, query: query))
        level = newLevel
        activeDevToolScope = nil
        query = ""
        selectedIndex = 0
        navigationRevision += 1
    }

    /// Pop one navigation level: restore the frame just below — its level and
    /// the search text the user had typed there, so a root search survives a
    /// drill-in round trip — or fall back to the root when the stack is empty.
    /// The restored level carries its own content (option lookup, list rows,
    /// detail state) inside its enum payload, so a Detail drilled out of a list
    /// returns to that list without a refetch. Selection restarts at the top:
    /// the view resets it on the query change anyway, and the row set may have
    /// shifted while drilled in.
    func popLevel() {
        guard let previous = navigationStack.popLast() else {
            popToRoot()
            return
        }
        level = previous.level
        // A frame pushed while a list page fetch was in flight froze
        // `isFetchingMore = true`, and the revision bump that made the push
        // safe also guaranteed the fetch's completion could never clear it.
        // Reset it here so the restored list's sentinel can claim a fresh
        // fetch instead of spinning forever.
        if case .list(var listLevel) = level {
            listLevel.isFetchingMore = false
            level = .list(listLevel)
        }
        activeDevToolScope = nil
        query = previous.query
        selectedIndex = 0
        navigationRevision += 1
    }

    func option(id: String) -> CommandPaletteOption? {
        guard case .options(let optionsLevel) = level else { return nil }
        return optionsLevel.optionsByID[id]
    }

    // MARK: - Resume across palette close/reopen

    /// Browsing pages survive dismissal within this process. Options require a
    /// parent that can rebuild their actions; transient argument inputs reset.
    var isResumablePage: Bool {
        switch level {
        case .detail, .list, .customPage: return true
        case .options(let options): return options.parent != nil
        case .root, .argumentInput, .pluginArgumentInput: return false
        }
    }

    func canResume(
        sourceExists: (PluginRowSourceKey) -> Bool,
        optionParentExists: (BuiltinItem) -> Bool = { _ in false },
        pageParentExists: (BuiltinItem) -> Bool = { _ in false }
    ) -> Bool {
        guard isResumablePage else { return false }
        return (navigationStack.map(\.level) + [level]).allSatisfy { frame in
            switch frame {
            case .detail(let detailLevel): return sourceExists(detailLevel.sourceKey)
            case .list(let listLevel): return sourceExists(listLevel.sourceKey)
            case .options(let options): return options.parent.map(optionParentExists) ?? false
            case .customPage(let pageLevel): return pageParentExists(pageLevel.parent)
            case .root, .argumentInput, .pluginArgumentInput: return true
            }
        }
    }

    enum ResumeRepair: Equatable {
        case reloadOptions(parent: BuiltinItem, selectedID: String?, generation: Int)
        case reloadDetail(sourceKey: PluginRowSourceKey, rowID: String, title: String, generation: Int)
        case reloadList(sourceKey: PluginRowSourceKey, listID: String, generation: Int)
        case appearCustomPage(parent: BuiltinItem, token: UUID, generation: Int)
    }

    func prepareForResume() -> ResumeRepair? {
        pendingConfirmation = nil
        navigationRevision += 1
        switch level {
        case .options(let options):
            guard let parent = options.parent else { return nil }
            let selectedID = commitSelection()?.id
            level = .options(OptionsLevel(parentTitle: options.parentTitle, parent: parent, options: []))
            return .reloadOptions(parent: parent, selectedID: selectedID, generation: navigationRevision)
        case .detail(var detailLevel):
            detailLevel.isFetchingMore = false
            level = .detail(detailLevel)
            if case .loading(let title) = detailLevel.content {
                return .reloadDetail(
                    sourceKey: detailLevel.sourceKey, rowID: detailLevel.rowID,
                    title: title, generation: navigationRevision
                )
            }
            return nil
        case .list(var listLevel):
            listLevel.isFetchingMore = false
            level = .list(listLevel)
            if case .loading = listLevel.content {
                return .reloadList(
                    sourceKey: listLevel.sourceKey, listID: listLevel.listID,
                    generation: navigationRevision
                )
            }
            return nil
        case .customPage(let pageLevel):
            return .appearCustomPage(
                parent: pageLevel.parent,
                token: pageLevel.token,
                generation: navigationRevision
            )
        case .root, .argumentInput, .pluginArgumentInput:
            return nil
        }
    }

    private(set) var scrollResetRevision: UInt64 = 0

    func updateHyperFlags(_ newFlags: Int) {
        if hyperFlags != newFlags {
            hyperFlags = newFlags
        }
    }

    func resetToRoot(
        sections: [CommandPaletteSection]? = nil,
        hyperFlags: Int? = nil,
        quicklinkTemplateCandidates: [QuicklinkTemplateCandidate]? = nil,
        pluginRowSources: [CommandPaletteExtensions.RowSourceRegistration]? = nil
    ) {
        if let hyperFlags {
            updateHyperFlags(hyperFlags)
        }
        if let sections {
            updateSections(
                sections,
                quicklinkTemplateCandidates: quicklinkTemplateCandidates,
                pluginRowSources: pluginRowSources
            )
        }
        portRefreshTask?.cancel()
        portRefreshTask = nil
        if pendingConfirmation != nil {
            pendingConfirmation = nil
        }
        if level != .root {
            level = .root
        }
        if !navigationStack.isEmpty {
            navigationStack = []
        }
        if activeDevToolScope != nil {
            activeDevToolScope = nil
        }
        if !query.isEmpty {
            query = ""
        }
        if selectedIndex != 0 {
            selectedIndex = 0
        }
        navigationRevision += 1
        scrollResetRevision &+= 1
    }

    func enterFreshArgumentInput(
        quicklinkID: UUID,
        title: String,
        link: String,
        openWithBundleID: String?,
        hyperFlags: Int? = nil
    ) {
        if let hyperFlags {
            updateHyperFlags(hyperFlags)
        }
        portRefreshTask?.cancel()
        portRefreshTask = nil
        if pendingConfirmation != nil {
            pendingConfirmation = nil
        }
        level = .root
        navigationStack = []
        activeDevToolScope = nil
        query = ""
        selectedIndex = 0
        enterArgumentInput(
            quicklinkID: quicklinkID,
            title: title,
            link: link,
            openWithBundleID: openWithBundleID
        )
    }

    func enterFreshCustomPage(
        parent: BuiltinItem,
        route: String?,
        page: PluginPalettePage,
        hyperFlags: Int? = nil
    ) {
        if let hyperFlags {
            updateHyperFlags(hyperFlags)
        }
        portRefreshTask?.cancel()
        portRefreshTask = nil
        if pendingConfirmation != nil {
            pendingConfirmation = nil
        }
        level = .root
        navigationStack = []
        activeDevToolScope = nil
        query = ""
        selectedIndex = 0
        enterCustomPage(parent: parent, route: route, page: page)
    }

    @discardableResult
    func updateSections(
        _ sections: [CommandPaletteSection],
        quicklinkTemplateCandidates: [QuicklinkTemplateCandidate]? = nil,
        pluginRowSources: [CommandPaletteExtensions.RowSourceRegistration]? = nil
    ) -> Bool {
        var changed = false
        if allSections != sections {
            allSections = sections
            changed = true
        }
        if let quicklinkTemplateCandidates,
           self.quicklinkTemplateCandidates != quicklinkTemplateCandidates {
            self.quicklinkTemplateCandidates = quicklinkTemplateCandidates
            changed = true
        }
        if let pluginRowSources {
            derivedCache = nil
            if !Self.rowSourcesEqual(rowSources, pluginRowSources) {
                rowSources = pluginRowSources
                let activeKeys = Set(pluginRowSources.map(\.key))
                pluginSourceRowsCache = pluginSourceRowsCache.filter { activeKeys.contains($0.key) }
                changed = true
            }
        }
        if changed {
            sectionsVersion &+= 1
            derivedCache = nil
        }
        return changed
    }

    private static func rowSourcesEqual(
        _ lhs: [CommandPaletteExtensions.RowSourceRegistration],
        _ rhs: [CommandPaletteExtensions.RowSourceRegistration]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { left, right in
            left.key == right.key
                && left.sectionTitleKey == right.sectionTitleKey
                && left.matchesSectionTitleAtRoot == right.matchesSectionTitleAtRoot
                && ObjectIdentifier(left.source) == ObjectIdentifier(right.source)
        }
    }

    // MARK: - Dev-tool scope badge (Raycast-style)

    /// The active dev-tool scope. When set, the search bar shows a badge instead
    /// of the magnifying glass and the list is exclusive to that tool's rows.
    private(set) var activeDevToolScope: DevToolScope?

    /// Space trigger: if the query is `<keyword> …`, absorb the keyword into a
    /// scope badge and keep only the remainder as the body. Re-entrant-safe (it
    /// no-ops once a scope is active). Call from the query `.onChange`.
    func absorbDevToolScopeIfNeeded() {
        guard isAtRoot, activeDevToolScope == nil else { return }
        guard let spaceIndex = query.firstIndex(where: \.isWhitespace) else { return }
        let keyword = String(query[query.startIndex..<spaceIndex])
        guard let scope = DevToolScope(keyword: keyword) else { return }
        activeDevToolScope = scope
        query = String(query[query.index(after: spaceIndex)...])
        selectedIndex = 0
    }

    /// Tab trigger: when the whole query is exactly a scoped keyword, absorb it.
    /// Returns whether a scope was absorbed.
    @discardableResult
    func tryAbsorbDevToolScope() -> Bool {
        guard isAtRoot, activeDevToolScope == nil else { return false }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard let scope = DevToolScope(keyword: trimmed) else { return false }
        activeDevToolScope = scope
        query = ""
        selectedIndex = 0
        return true
    }

    /// Drop the active scope (Backspace on an empty body, or Esc).
    func removeDevToolScope() {
        activeDevToolScope = nil
        query = ""
        selectedIndex = 0
    }

    // MARK: - Quicklink keyword badge (Raycast-style)

    /// Tab trigger: when the whole query is exactly a Search Template Quicklink's
    /// keyword, absorb it into an argument-input badge so the user types only the
    /// query next. Returns whether one was absorbed. Mirrors
    /// `tryAbsorbDevToolScope`; call it only after the dev-tool attempt so a
    /// dev-tool keyword still wins a collision.
    @discardableResult
    func tryAbsorbQuicklinkKeyword() -> Bool {
        guard isAtRoot, activeDevToolScope == nil else { return false }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        guard let candidate = quicklinkTemplateCandidates.first(where: { candidate in
            guard let keyword = candidate.keyword else { return false }
            return keyword.compare(trimmed, options: .caseInsensitive) == .orderedSame
        }) else { return false }
        enterArgumentInput(
            quicklinkID: candidate.id,
            title: candidate.title,
            link: candidate.link,
            openWithBundleID: candidate.openWithBundleID,
            keyword: candidate.keyword
        )
        return true
    }

    /// Scoped tools whose keyword starts with the current (unscoped) query — the
    /// completion hints shown while the user is still typing a keyword.
    func devToolScopeSuggestions(matching query: String) -> [DevToolScope] {
        guard activeDevToolScope == nil else { return [] }
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return [] }
        return DevToolScope.allCases.filter { $0.keyword.hasPrefix(needle) }
    }

    var isCurrencyContext: Bool {
        resolvedSnapshot().isCurrencyContext
    }

    /// Enter a scope directly (committing a suggestion row), clearing the body so
    /// the user types only the conversion input next.
    func enterDevToolScope(_ scope: DevToolScope) {
        activeDevToolScope = scope
        query = ""
        selectedIndex = 0
    }

    // MARK: - Destructive-action confirmation

    /// A confirmation awaiting the user's decision. Held on the MainActor (like
    /// `CommandPaletteOption`) because `perform` is a non-Sendable closure.
    struct PendingConfirmation {
        let confirmation: CommandPaletteConfirmation
        let perform: @MainActor () async -> Void
    }

    private(set) var pendingConfirmation: PendingConfirmation?
    var isConfirming: Bool { pendingConfirmation != nil }

    /// Hold a destructive action behind a confirmation card instead of running
    /// it immediately. The window controller runs `perform` on confirm.
    func requestConfirmation(_ confirmation: CommandPaletteConfirmation,
                             perform: @escaping @MainActor () async -> Void) {
        pendingConfirmation = PendingConfirmation(confirmation: confirmation, perform: perform)
    }

    func cancelConfirmation() { pendingConfirmation = nil }

    /// What the window controller should do after applying the Esc-key policy.
    /// `.poppedToRoot` names the non-dismiss, non-clear outcome — it pops one
    /// navigation level, which lands on the root or an intermediate list (a
    /// Detail drilled out of a list pops back to that list). The window
    /// controller only distinguishes `.dismiss` from the rest.
    enum EscapeOutcome: Equatable { case clearedQuery, poppedToRoot, dismiss }

    /// Esc-key policy: a non-empty query is cleared first (at any level); an empty
    /// query sheds an active dev-tool scope, then pops one navigation level from a
    /// drill-in (list -> root, detail -> the list or root it came from), or asks
    /// the window to dismiss at the root.
    @discardableResult
    func handleEscape() -> EscapeOutcome {
        if !query.isEmpty {
            query = ""
            // Reset the selection ourselves rather than relying on the view's
            // `.onChange(of: query)`, matching popToRoot()/enterOptions().
            selectedIndex = 0
            return .clearedQuery
        }
        // Empty body but a dev-tool scope is active: shed the badge first.
        if activeDevToolScope != nil {
            removeDevToolScope()
            return .poppedToRoot
        }
        if isAtRoot { return .dismiss }
        popLevel()
        return .poppedToRoot
    }

    var filteredOptionEntries: [PanelEntry] {
        guard case .options = level else { return [] }
        return resolvedSnapshot().flatEntries
    }

    private func computeFilteredOptionEntries(
        _ optionsLevel: OptionsLevel,
        trimmed: String
    ) -> [PanelEntry] {
        guard !trimmed.isEmpty else { return optionsLevel.entries }
        return CommandPaletteQueryMatch.ranked(optionsLevel.entries) { entry in
            CommandPaletteQueryMatch.rank(
                titles: [entry.title],
                secondary: [entry.subtitle].compactMap { $0 },
                query: trimmed
            )
        }.map(\.item)
    }

    private(set) var pluginRowRevision = 0

    func notePluginRowsChanged() {
        derivedCache = nil
        pluginSourceRowsCache.removeAll(keepingCapacity: true)
        pluginRowRevision += 1
    }

    private(set) var allSections: [CommandPaletteSection]
    private(set) var quicklinkTemplateCandidates: [QuicklinkTemplateCandidate]
    private(set) var hyperFlags: Int
    private let portInventory: PortInventory
    private var portRefreshTask: Task<Void, Never>?
    private var rowSources: [CommandPaletteExtensions.RowSourceRegistration]
    private let currencyRatesProvider: () -> RateTable?

    @ObservationIgnored private var sectionsVersion: UInt64 = 0
    @ObservationIgnored private var derivedCache: DerivedCache?
    @ObservationIgnored private var pluginSourceRowsCache: [PluginRowSourceKey: CachedPluginSourceRows] = [:]

    private enum PluginRowRevisionToken: Equatable {
        case revision(UInt64)
        case rows([PluginRowDescriptor])
    }

    private struct PluginRowSourceToken: Equatable {
        let key: PluginRowSourceKey
        let sourceIdentifier: ObjectIdentifier
        let sectionTitleKey: String
        let matchesSectionTitleAtRoot: Bool
        let loadState: PluginRowLoadState
        let contentToken: PluginRowRevisionToken
    }

    private struct CachedPluginSourceRows {
        let sourceIdentifier: ObjectIdentifier
        let loadState: PluginRowLoadState
        let rowsRevision: UInt64
        let localizationRevision: UInt64
        let rows: [PluginRowDescriptor]
    }

    private struct PluginRowSnapshot {
        let key: PluginRowSourceKey
        let sectionTitleKey: String
        let matchesSectionTitleAtRoot: Bool
        let loadState: PluginRowLoadState
        let rows: [PluginRowDescriptor]
    }

    private struct DerivedKey: Equatable {
        let level: Level
        let query: String
        let activeDevToolScope: DevToolScope?
        let sectionsVersion: UInt64
        let pluginRowRevision: Int
        let localizationRevision: UInt64
        let portRecords: [PortRecord]?
        let currencyRates: RateTable?
        let pluginRowSourceTokens: [PluginRowSourceToken]?
    }

    struct Snapshot {
        let filteredSections: [CommandPaletteSection]
        let flattenedItems: [CommandPalettePicker.CommandPaletteListItem]
        let flatEntries: [PanelEntry]
        let isCurrencyContext: Bool
    }

    private struct DerivedCache {
        let key: DerivedKey
        let snapshot: Snapshot
    }

    init(
        sections: [CommandPaletteSection],
        hyperFlags: Int,
        quicklinkTemplateCandidates: [QuicklinkTemplateCandidate] = [],
        portInventory: PortInventory = .shared,
        rowSources: [CommandPaletteExtensions.RowSourceRegistration] = CommandPaletteExtensions.shared.rowSources,
        currencyRatesProvider: @escaping () -> RateTable? = { CurrencyRatesService.shared.rateTable }
    ) {
        self.allSections = sections
        self.quicklinkTemplateCandidates = quicklinkTemplateCandidates
        self.hyperFlags = hyperFlags
        self.portInventory = portInventory
        self.rowSources = rowSources
        self.currencyRatesProvider = currencyRatesProvider
    }

    /// Returns the cached derived palette snapshot in one lookup so SwiftUI
    /// render passes can read `flatEntries`, `flattenedItems`, and
    /// `isCurrencyContext` without re-validating `DerivedKey` repeatedly.
    func currentSnapshot() -> Snapshot {
        resolvedSnapshot()
    }

    var filteredSections: [CommandPaletteSection] {
        resolvedSnapshot().filteredSections
    }

    var flattenedItems: [CommandPalettePicker.CommandPaletteListItem] {
        resolvedSnapshot().flattenedItems
    }

    private func resolvedSnapshot() -> Snapshot {
        let currentLevel = level
        let currentQuery = query
        let currentScope = activeDevToolScope
        _ = allSections
        _ = quicklinkTemplateCandidates
        let currentPluginRowRev = pluginRowRevision
        let currentLocalizationRev = LocalizationManager.shared.revision

        let trimmed = currentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let needsDynamicRootData = currentLevel == .root && currentScope == nil && !trimmed.isEmpty
        let currentPortRecords: [PortRecord]? =
            (needsDynamicRootData && Self.portSearchNeedle(from: trimmed) != nil)
            ? portInventory.records
            : nil
        let currentRates: RateTable? = needsDynamicRootData ? currencyRatesProvider() : nil
        let currentPluginTokens: [PluginRowSourceToken]? =
            (needsDynamicRootData && !rowSources.isEmpty)
            ? capturePluginRowSourceTokens()
            : nil

        let key = DerivedKey(
            level: currentLevel,
            query: currentQuery,
            activeDevToolScope: currentScope,
            sectionsVersion: sectionsVersion,
            pluginRowRevision: currentPluginRowRev,
            localizationRevision: currentLocalizationRev,
            portRecords: currentPortRecords,
            currencyRates: currentRates,
            pluginRowSourceTokens: currentPluginTokens
        )
        if let cached = derivedCache, cached.key == key {
            return cached.snapshot
        }

        let pluginRowSnapshots = currentPluginTokens.map {
            resolvePluginRowSnapshots(from: $0, localizationRevision: currentLocalizationRev)
        } ?? []

        let snapshot = computeSnapshot(
            level: currentLevel,
            query: currentQuery,
            trimmed: trimmed,
            scope: currentScope,
            rates: currentRates,
            pluginRowSnapshots: pluginRowSnapshots
        )
        derivedCache = DerivedCache(key: key, snapshot: snapshot)
        return snapshot
    }

    /// Reads only cheap `loadState` + `rowsRevision` integers for versioned
    /// sources so cache hits (arrows, SwiftUI re-renders) never invoke `rows()`
    /// or deep-compare `[PluginRowDescriptor]` arrays. Unversioned sources
    /// (`rowsRevision == nil`) fall back to capturing `rows()` directly.
    private func capturePluginRowSourceTokens() -> [PluginRowSourceToken] {
        rowSources.map { registration in
            let loadState = registration.source.loadState
            let contentToken: PluginRowRevisionToken
            if case .ready = loadState {
                if let revision = registration.source.rowsRevision {
                    contentToken = .revision(revision)
                } else {
                    contentToken = .rows(registration.source.rows())
                }
            } else {
                contentToken = .revision(0)
            }
            return PluginRowSourceToken(
                key: registration.key,
                sourceIdentifier: ObjectIdentifier(registration.source),
                sectionTitleKey: registration.sectionTitleKey,
                matchesSectionTitleAtRoot: registration.matchesSectionTitleAtRoot,
                loadState: loadState,
                contentToken: contentToken
            )
        }
    }

    private func resolvePluginRowSnapshots(
        from tokens: [PluginRowSourceToken],
        localizationRevision: UInt64
    ) -> [PluginRowSnapshot] {
        zip(rowSources, tokens).map { registration, token in
            let rows: [PluginRowDescriptor]
            switch token.loadState {
            case .ready:
                switch token.contentToken {
                case .rows(let captured):
                    rows = captured
                case .revision(let revision):
                    if let cached = pluginSourceRowsCache[token.key],
                       cached.sourceIdentifier == token.sourceIdentifier,
                       cached.loadState == token.loadState,
                       cached.rowsRevision == revision,
                       cached.localizationRevision == localizationRevision {
                        rows = cached.rows
                    } else {
                        let fetched = registration.source.rows()
                        pluginSourceRowsCache[token.key] = CachedPluginSourceRows(
                            sourceIdentifier: token.sourceIdentifier,
                            loadState: token.loadState,
                            rowsRevision: revision,
                            localizationRevision: localizationRevision,
                            rows: fetched
                        )
                        rows = fetched
                    }
                }
            case .loading, .failed:
                rows = []
            }
            return PluginRowSnapshot(
                key: token.key,
                sectionTitleKey: token.sectionTitleKey,
                matchesSectionTitleAtRoot: token.matchesSectionTitleAtRoot,
                loadState: token.loadState,
                rows: rows
            )
        }
    }

    private func computeSnapshot(
        level: Level,
        query: String,
        trimmed: String,
        scope: DevToolScope?,
        rates: RateTable?,
        pluginRowSnapshots: [PluginRowSnapshot]
    ) -> Snapshot {
        switch level {
        case .root:
            let sections: [CommandPaletteSection]
            var currencyContext = false
            if let scope {
                let results = DevTools.results(scope: scope, body: query)
                sections = results.isEmpty ? [] : [makeDevToolsSection(from: results)]
            } else if trimmed.isEmpty {
                sections = allSections
            } else {
                var ranked = rankedRootSections(query: trimmed, pluginRowSnapshots: pluginRowSnapshots)
                if let dev = devToolsSection(matching: trimmed) {
                    ranked.insert(dev, at: 0)
                }
                if let ports = portSection(matching: trimmed) {
                    ranked.insert(ports, at: 0)
                }
                if let conversion = conversionSection(matching: trimmed, rates: rates) {
                    ranked.insert(conversion, at: 0)
                }
                if let calc = calcSection(matching: trimmed) {
                    ranked.insert(calc, at: 0)
                }
                if let suggestions = devToolSuggestionSection(matching: trimmed) {
                    ranked.insert(suggestions, at: 0)
                }
                if let quicklinkArgument = quicklinkArgumentSection(matching: trimmed) {
                    ranked.insert(quicklinkArgument, at: 0)
                }
                sections = ranked
            }
            let flat = sections.flatMap(\.entries)
            if scope == nil && !trimmed.isEmpty {
                let hasCurrencyRow = flat.contains { entry in
                    if case .conversion(let result) = entry.source { return result.kind == .currency }
                    return false
                }
                currencyContext = hasCurrencyRow || (rates == nil && CurrencyConversion.isCurrencyQuery(query))
            }
            let items = CommandPalettePicker.CommandPaletteListItem.flatten(sections)
            return Snapshot(
                filteredSections: sections,
                flattenedItems: items,
                flatEntries: flat,
                isCurrencyContext: currencyContext
            )
        case .options(let optionsLevel):
            return Snapshot(
                filteredSections: [],
                flattenedItems: [],
                flatEntries: computeFilteredOptionEntries(optionsLevel, trimmed: trimmed),
                isCurrencyContext: false
            )
        case .argumentInput:
            return Snapshot(
                filteredSections: [],
                flattenedItems: [],
                flatEntries: argumentInputEntry().map { [$0] } ?? [],
                isCurrencyContext: false
            )
        case .pluginArgumentInput:
            return Snapshot(
                filteredSections: [],
                flattenedItems: [],
                flatEntries: pluginArgumentInputEntry().map { [$0] } ?? [],
                isCurrencyContext: false
            )
        case .detail, .customPage:
            return Snapshot(
                filteredSections: [],
                flattenedItems: [],
                flatEntries: [],
                isCurrencyContext: false
            )
        case .list(let listLevel):
            return Snapshot(
                filteredSections: [],
                flattenedItems: [],
                flatEntries: listEntries(listLevel),
                isCurrencyContext: false
            )
        }
    }

    private func rankedRootSections(
        query: String,
        pluginRowSnapshots: [PluginRowSnapshot]
    ) -> [CommandPaletteSection] {
        var rankedSections: [(section: CommandPaletteSection, key: CommandPaletteQueryMatch.Key)] = []
        rankedSections.reserveCapacity(allSections.count + pluginRowSnapshots.count)

        for (sectionIndex, section) in allSections.enumerated() {
            let survivors = CommandPaletteQueryMatch.ranked(section.entries) {
                rootRank(of: $0, query: query)
            }
            guard let best = survivors.first?.rank else { continue }
            rankedSections.append((
                section: CommandPaletteSection(rawTitleKey: section.titleKey, entries: survivors.map(\.item)),
                key: CommandPaletteQueryMatch.Key(rank: best, index: sectionIndex)
            ))
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let pluginSectionBaseIndex = allSections.count
            for (offset, snapshot) in pluginRowSnapshots.enumerated() {
                let sectionIndex = pluginSectionBaseIndex + offset
                switch snapshot.loadState {
                case .loading:
                    let entry = Self.pluginRowStatusEntry(
                        sourceKey: snapshot.key, status: .loading, message: nil
                    )
                    rankedSections.append((
                        section: CommandPaletteSection(rawTitleKey: snapshot.sectionTitleKey, entries: [entry]),
                        key: CommandPaletteQueryMatch.Key(
                            rank: Self.statusEntryRank(entry, query: query),
                            index: sectionIndex
                        )
                    ))
                case .failed(let message):
                    let entry = Self.pluginRowStatusEntry(
                        sourceKey: snapshot.key, status: .error, message: message
                    )
                    rankedSections.append((
                        section: CommandPaletteSection(rawTitleKey: snapshot.sectionTitleKey, entries: [entry]),
                        key: CommandPaletteQueryMatch.Key(
                            rank: Self.statusEntryRank(entry, query: query),
                            index: sectionIndex
                        )
                    ))
                case .ready:
                    let includeAllForSection = snapshot.matchesSectionTitleAtRoot
                        && L(raw: snapshot.sectionTitleKey).localizedCaseInsensitiveContains(trimmed)
                    let rankedRows = Self.rankedFilteredPluginRows(
                        snapshot.rows,
                        query: trimmed,
                        includeUnmatchedAsOther: includeAllForSection
                    )
                    guard let best = rankedRows.first?.rank else { continue }
                    let entries = rankedRows.enumerated().map { index, item in
                        Self.pluginRowEntry(
                            sourceKey: snapshot.key,
                            descriptor: item.row,
                            displayOrder: Double(index)
                        )
                    }
                    rankedSections.append((
                        section: CommandPaletteSection(rawTitleKey: snapshot.sectionTitleKey, entries: entries),
                        key: CommandPaletteQueryMatch.Key(rank: best, index: sectionIndex)
                    ))
                }
            }
        }

        rankedSections.sort { $0.key < $1.key }
        return rankedSections.map(\.section)
    }

    private static func statusEntryRank(
        _ entry: PanelEntry,
        query: String
    ) -> CommandPaletteQueryMatch.Rank {
        if case .pluginRow(_, let descriptor) = entry.source {
            return pluginRowRank(descriptor, query: query) ?? .other
        }
        return .other
    }

    private func rootRank(of entry: PanelEntry, query: String) -> CommandPaletteQueryMatch.Rank? {
        CommandPaletteQueryMatch.rank(
            titles: [entry.localizedTitle(), entry.title],
            secondary: entry.searchAliases,
            wordStartAliases: entry.wordStartAliases,
            query: query
        )
    }

    /// One plugin level's row content — a row source's load state at the root,
    /// or a pushed list's `ListContent` — unified so both levels share the
    /// status-row / enumeration scaffold in `pluginContentEntries`.
    private enum PluginRowsContent {
        case loading
        case failed(String?)
        case rows([PluginRowDescriptor])
    }

    /// The visible entries for one plugin level: a single non-interactive status
    /// row while loading or failed (so the level is visibly building instead of
    /// hanging or vanishing), otherwise one entry per already-filtered
    /// descriptor.
    private static func pluginContentEntries(
        sourceKey: PluginRowSourceKey,
        content: PluginRowsContent
    ) -> [PanelEntry] {
        switch content {
        case .loading:
            return [pluginRowStatusEntry(sourceKey: sourceKey, status: .loading, message: nil)]
        case .failed(let message):
            return [pluginRowStatusEntry(sourceKey: sourceKey, status: .error, message: message)]
        case .rows(let rows):
            return rows.enumerated().map { index, descriptor in
                pluginRowEntry(sourceKey: sourceKey, descriptor: descriptor, displayOrder: Double(index))
            }
        }
    }

    /// Root-level plugin-row filtering (pure, so it is unit-tested without the
    /// palette). Mirrors Raycast: typing an extension's display name surfaces
    /// all of its rows, so a query matching `sectionTitle` shows every row;
    /// otherwise each row is kept when the query matches its own title or
    /// subtitle (`pluginRowMatches`). Survivors are then ranked so a title
    /// prefix outranks a later or subtitle hit. Case-insensitive throughout.
    /// An empty query yields nothing — plugin rows are query-gated at the root.
    nonisolated static func filterRootPluginRows(
        _ rows: [PluginRowDescriptor],
        query: String,
        sectionTitle: String,
        matchesSectionTitle: Bool = true
    ) -> [PluginRowDescriptor] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let includeAllForSection = matchesSectionTitle
            && sectionTitle.localizedCaseInsensitiveContains(trimmed)
        return rankedFilteredPluginRows(
            rows,
            query: trimmed,
            includeUnmatchedAsOther: includeAllForSection
        ).map(\.row)
    }

    /// Whether a plugin row matches a query on its own text — title or subtitle,
    /// case-insensitively. Shared by the root and pushed-list levels; the root
    /// level additionally shows every row when the section title itself matches.
    nonisolated static func pluginRowMatches(_ row: PluginRowDescriptor, query: String) -> Bool {
        pluginRowRank(row, query: query) != nil
    }

    /// Filters and ranks plugin rows in a single pass so each row's rank is
    /// computed at most once. Rows kept only because the section title matched
    /// stay at `.other` so they sort after real title matches without dropping.
    nonisolated private static func rankedFilteredPluginRows(
        _ rows: [PluginRowDescriptor],
        query: String,
        includeUnmatchedAsOther: Bool
    ) -> [(row: PluginRowDescriptor, rank: CommandPaletteQueryMatch.Rank)] {
        var matched: [(row: PluginRowDescriptor, key: CommandPaletteQueryMatch.Key)] = []
        if includeUnmatchedAsOther {
            matched.reserveCapacity(rows.count)
        }
        for (index, row) in rows.enumerated() {
            if let rank = pluginRowRank(row, query: query) {
                matched.append((row, CommandPaletteQueryMatch.Key(rank: rank, index: index)))
            } else if includeUnmatchedAsOther {
                matched.append((row, CommandPaletteQueryMatch.Key(rank: .other, index: index)))
            }
        }
        matched.sort { $0.key < $1.key }
        return matched.map { (row: $0.row, rank: $0.key.rank) }
    }

    nonisolated private static func pluginRowRank(
        _ row: PluginRowDescriptor,
        query: String
    ) -> CommandPaletteQueryMatch.Rank? {
        CommandPaletteQueryMatch.rank(
            titles: [row.title],
            secondary: [row.subtitle].compactMap { $0 },
            query: query
        )
    }

    /// The two host-synthesized status rows for an async plugin row source. Both
    /// carry `.noAction` so committing them does nothing (the palette stays open
    /// rather than hanging or closing on a loading/error row, user story 9).
    enum PluginRowStatus { case loading, error }

    private static func pluginRowStatusEntry(
        sourceKey: PluginRowSourceKey,
        status: PluginRowStatus,
        message: String?
    ) -> PanelEntry {
        let descriptor: PluginRowDescriptor
        switch status {
        case .loading:
            descriptor = PluginRowDescriptor(
                id: "__anydoor.status.loading",
                title: L(.commandPalettePluginRowLoading),
                symbol: "hourglass",
                actionLabel: "",
                commit: .noAction
            )
        case .error:
            let title = if let message, !message.isEmpty {
                message
            } else {
                L(.commandPalettePluginRowError)
            }
            descriptor = PluginRowDescriptor(
                id: "__anydoor.status.error",
                title: title,
                symbol: "exclamationmark.triangle",
                actionLabel: "",
                commit: .noAction
            )
        }
        return pluginRowEntry(sourceKey: sourceKey, descriptor: descriptor, displayOrder: 0)
    }

    private static func pluginRowEntry(
        sourceKey: PluginRowSourceKey,
        descriptor: PluginRowDescriptor,
        displayOrder: Double
    ) -> PanelEntry {
        .paletteRow(
            source: .pluginRow(sourceKey: sourceKey, descriptor: descriptor),
            displayOrder: displayOrder,
            title: descriptor.title,
            subtitle: descriptor.subtitle,
            symbol: descriptor.symbol
        )
    }

    private func quicklinkArgumentSection(matching query: String) -> CommandPaletteSection? {
        guard let match = QuicklinkInlineArgumentResolver.resolve(
            query: query,
            candidates: quicklinkTemplateCandidates
        ) else { return nil }
        return CommandPaletteSection(
            titleKey: .commandPaletteSectionCommands,
            entries: [
                Self.quicklinkArgumentEntry(
                    quicklinkID: match.quicklinkID,
                    title: match.title,
                    argument: match.argument,
                    substitutedLink: match.substitutedLink,
                    openWithBundleID: match.openWithBundleID
                )
            ]
        )
    }

    private static func quicklinkArgumentEntry(
        quicklinkID: UUID,
        title: String,
        argument: String,
        substitutedLink: String?,
        openWithBundleID: String?
    ) -> PanelEntry {
        return .paletteRow(
            source: .quicklinkArgument(id: quicklinkID, argument: argument),
            displayOrder: 0,
            title: "\(title) — \(argument)",
            subtitle: substitutedLink,
            symbol: "link",
            quicklinkIcon: substitutedLink.map {
                QuicklinkIconRequest(link: $0, openWithBundleID: openWithBundleID)
            }
        )
    }

    /// Builds a one-row "Calculator" section when `query` is a calc expression.
    /// Inserted at the top of `filteredSections`, so it is selected by default
    /// and Return copies the result immediately.
    private func calcSection(matching query: String) -> CommandPaletteSection? {
        guard let result = Calculator.evaluate(query: query) else { return nil }
        let entry = PanelEntry.paletteRow(
            source: .calcResult(result),
            displayOrder: 0,
            title: result.display,
            subtitle: query.trimmingCharacters(in: .whitespacesAndNewlines),
            symbol: "function"
        )
        return CommandPaletteSection(titleKey: .commandPaletteSectionCalculator, entries: [entry])
    }

    /// Builds a "Developer Tools" section from `DevTools.detect`, one row per
    /// conversion (Base64 / URL / JSON / hash / timestamp). Committing a row
    /// copies its output. The tool name is resolved to a localized subtitle here
    /// so the pure `DevTools` core stays free of UI/localization concerns.
    private func devToolsSection(matching query: String) -> CommandPaletteSection? {
        let results = DevTools.detect(query: query)
        return results.isEmpty ? nil : makeDevToolsSection(from: results)
    }

    private func conversionSection(matching query: String, rates: RateTable?) -> CommandPaletteSection? {
        let results = Conversions.detect(
            query: query,
            rates: rates,
            now: Date(),
            localZone: .current
        )
        guard !results.isEmpty else { return nil }
        let entries = results.enumerated().map { index, result in
            PanelEntry.paletteRow(
                source: .conversion(result),
                displayOrder: Double(index),
                title: result.display,
                subtitle: Self.conversionSubtitle(for: result),
                symbol: result.symbol
            )
        }
        return CommandPaletteSection(titleKey: .commandPaletteSectionConversion, entries: entries)
    }

    /// The row subtitle for a conversion. Currency wraps its rate date in a
    /// localized "as of …"; unit / time-zone rows show their plain detail string.
    static func conversionSubtitle(for result: ConversionResult) -> String {
        switch result.kind {
        case .currency: return L(.conversionCurrencyAsOf, result.detail)
        case .unit, .timeZone: return result.detail
        }
    }

    /// Builds a "Developer Tools" hint section while the query is still a prefix
    /// of one or more scoped keywords. Committing a row enters that scope.
    private func devToolSuggestionSection(matching query: String) -> CommandPaletteSection? {
        let scopes = devToolScopeSuggestions(matching: query)
        guard !scopes.isEmpty else { return nil }
        let entries = scopes.enumerated().map { index, scope in
            PanelEntry.paletteRow(
                source: .devToolScopeSuggestion(scope),
                displayOrder: Double(index),
                title: scope.badgeLabel,
                subtitle: L(.commandPaletteDevToolScopeSuggestionHint),
                symbol: "hammer"
            )
        }
        return CommandPaletteSection(titleKey: .commandPaletteSectionDevTools, entries: entries)
    }

    /// Builds the "Developer Tools" section from already-evaluated results.
    /// Shared by the auto-detect path (`devToolsSection`) and the scope path.
    private func makeDevToolsSection(from results: [DevToolResult]) -> CommandPaletteSection {
        let entries = results.enumerated().map { index, result in
            PanelEntry.paletteRow(
                source: .devTool(result),
                displayOrder: Double(index),
                title: result.output,
                subtitle: L(Self.devToolLabelKey(result.toolID)),
                symbol: "hammer"
            )
        }
        return CommandPaletteSection(titleKey: .commandPaletteSectionDevTools, entries: entries)
    }

    /// Maps a `DevToolResult.toolID` to its localized tool-name label key.
    static func devToolLabelKey(_ toolID: String) -> L10n.Key {
        switch toolID {
        case "base64.encode": return .devToolBase64Encode
        case "base64.decode": return .devToolBase64Decode
        case "url.encode": return .devToolURLEncode
        case "url.decode": return .devToolURLDecode
        case "json.pretty": return .devToolJSONPretty
        case "json.minify": return .devToolJSONMinify
        case "hash.md5": return .devToolHashMD5
        case "hash.sha1": return .devToolHashSHA1
        case "hash.sha256": return .devToolHashSHA256
        case "ts.local": return .devToolTimestampLocal
        case "ts.utc": return .devToolTimestampUTC
        case "ts.iso": return .devToolTimestampISO
        default: return .commandPaletteSectionDevTools
        }
    }

    /// Refresh the listening-port inventory when the query looks like a port
    /// number, so the "Ports" section reflects the live state. Coalesced so a
    /// burst of keystrokes triggers at most one in-flight scan.
    func refreshPortsIfNeeded() {
        // In dev-tool scope mode the list is exclusive to that tool, so ports can
        // never surface — skip the scan even if the body looks like a port number.
        guard isAtRoot else { return }
        guard activeDevToolScope == nil else { return }
        guard Self.portSearchNeedle(from: query) != nil else { return }
        guard !portInventory.isRefreshing, portRefreshTask == nil else { return }

        portRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.portInventory.refresh()
            self.portRefreshTask = nil
        }
    }

    /// Builds a "Ports" section listing every listening TCP port whose number
    /// contains the (numeric) query. Inserted at the top of `filteredSections`
    /// so a port lookup surfaces immediately; Return on a row kills the process.
    private func portSection(matching query: String) -> CommandPaletteSection? {
        guard let needle = Self.portSearchNeedle(from: query) else { return nil }
        let entries = portInventory.records
            .filter { String($0.port).contains(needle) }
            .sorted(by: Self.sortPorts)
            .map { Self.portEntry(for: $0) }
        guard !entries.isEmpty else { return nil }
        return CommandPaletteSection(titleKey: .commandPaletteSectionPorts, entries: entries)
    }

    private static func portSearchNeedle(from query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawNeedle = trimmed.hasPrefix(":") ? String(trimmed.dropFirst()) : trimmed
        guard !rawNeedle.isEmpty, rawNeedle.allSatisfy(\.isNumber) else { return nil }
        return rawNeedle
    }

    private static func sortPorts(_ lhs: PortRecord, _ rhs: PortRecord) -> Bool {
        if lhs.port != rhs.port { return lhs.port < rhs.port }
        let nameOrder = lhs.processName.localizedCaseInsensitiveCompare(rhs.processName)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return lhs.pid < rhs.pid
    }

    private static func portEntry(for record: PortRecord) -> PanelEntry {
        .paletteRow(
            source: .portRecord(record),
            displayOrder: Double(record.port),
            title: record.processName,
            subtitle: L(.commandPalettePortSubtitle, String(record.port), String(record.pid)),
            symbol: "xmark.circle.fill"
        )
    }

    var flatEntries: [PanelEntry] {
        resolvedSnapshot().flatEntries
    }

    /// The committable rows for a pushed plugin list: a single non-interactive
    /// status row while loading or failed, otherwise the plugin's rows filtered
    /// by the second-level query (empty query shows all, like the options level).
    /// Each row keeps its own declared commit semantics, so a `pushDetail` row
    /// inside a list still pushes a Detail on top of it.
    private func listEntries(_ listLevel: ListLevel) -> [PanelEntry] {
        let content: PluginRowsContent
        switch listLevel.content {
        case .loading:
            content = .loading
        case .failed(let message):
            content = .failed(message)
        case .loaded(let rows):
            // Inside a pushed list the plugin context is already chosen, so this
            // level matches each row's title or subtitle only (not the section
            // title). An empty query shows all, like the options level.
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            content = .rows(
                trimmed.isEmpty
                    ? rows
                    : Self.rankedFilteredPluginRows(
                        rows,
                        query: trimmed,
                        includeUnmatchedAsOther: false
                    ).map(\.row)
            )
        }
        return Self.pluginContentEntries(sourceKey: listLevel.sourceKey, content: content)
    }

    /// The single committable row while a plugin row's Argument input is active:
    /// a synthesized row carrying `.runArgument(text)`, so committing routes back
    /// through the row's plugin action with the entered text.
    private func pluginArgumentInputEntry() -> PanelEntry? {
        guard case .pluginArgumentInput(let sourceKey, let rowID, let title, _) = level else {
            return nil
        }
        let argument = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !argument.isEmpty else { return nil }
        let descriptor = PluginRowDescriptor(
            id: rowID,
            title: "\(title) — \(argument)",
            symbol: "puzzlepiece.extension",
            commit: .runArgument(argument)
        )
        return Self.pluginRowEntry(sourceKey: sourceKey, descriptor: descriptor, displayOrder: 0)
    }

    private func argumentInputEntry() -> PanelEntry? {
        guard case .argumentInput(let quicklinkID, let title, let link, let openWithBundleID, _) = level else {
            return nil
        }
        let argument = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !argument.isEmpty else { return nil }
        return Self.quicklinkArgumentEntry(
            quicklinkID: quicklinkID,
            title: title,
            argument: argument,
            substitutedLink: QuicklinkOpener.substitutedTemplateLink(link: link, argument: argument),
            openWithBundleID: openWithBundleID
        )
    }

    func moveDown() {
        let count = flatEntries.count
        guard count > 0 else { return }
        selectedIndex = min(selectedIndex + 1, count - 1)
    }

    func moveUp() {
        let count = flatEntries.count
        guard count > 0 else { return }
        selectedIndex = max(selectedIndex - 1, 0)
    }

    /// Moves the selection to a listed row, so a row's context menu acts on
    /// the highlighted row. An unlisted id leaves the selection unchanged.
    func select(entryID: String) {
        guard let index = flatEntries.firstIndex(where: { $0.id == entryID }) else { return }
        selectedIndex = index
    }

    func commitSelection() -> PanelEntry? {
        let list = flatEntries
        guard list.indices.contains(selectedIndex) else { return list.first }
        return list[selectedIndex]
    }

}
