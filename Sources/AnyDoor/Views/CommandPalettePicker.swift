import SwiftUI
import AppKit
import PluginInterface

struct CommandPalettePicker: View {
    @Bindable var state: CommandPaletteState
    let onSelect: (PanelEntry) -> Void
    /// Builds an application row's context menu, the same one ⌘K opens; nil
    /// when the app can no longer be resolved.
    let appMenu: (PanelEntry) -> NSMenu?
    let onCancel: () -> Void
    let onConfirm: () -> Void
    let onRefreshRates: () -> Void
    /// Opens a markdown link tapped inside the Detail pane. The controller
    /// scheme-guards and dismisses (plugin-supplied URLs, ADR-0009).
    let onOpenDetailLink: (URL) -> Void
    /// Fired when the Detail's bottom sentinel scrolls into view; the
    /// controller fetches the next chunk through the state's load-more gate.
    let onLoadDetailMore: () -> Void
    /// Fired when a pushed list's bottom sentinel scrolls into view; the
    /// controller fetches the next page through the state's load-more gate.
    let onLoadListMore: () -> Void
    /// Fired when a Detail footer action is pressed; the controller rebuilds
    /// the document through the plugin's `detailAction` entry point.
    let onDetailAction: (String) -> Void
    /// Fired by the failed Detail's retry button; the controller re-requests
    /// the document through the state's retry gate.
    let onRetryDetail: () -> Void
    /// Fired by a failed pushed list's retry button; the controller re-requests
    /// the rows through the state's retry gate.
    let onRetryList: () -> Void
    let onSearchFieldActiveChange: (Bool) -> Void
    let makeCustomPageContext: () -> PluginPalettePageContext
    let registerSearchAnchor: (CommandPaletteSearchAnchorView, String, String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let customPage = state.customPageLevel {
                customPage.page.makeContent(makeCustomPageContext())
                    .id(customPage.token)
            } else if state.isInDetail {
                backHeader
                CommandPaletteDivider()
                detailView
            } else {
                let snapshot = state.currentSnapshot()
                let entries = snapshot.flatEntries
                // Argument-input mode carries its own search-field badge (Raycast
                // style), so only the options level shows the back header.
                if backHeaderTitle != nil { backHeader }

                searchField

                CommandPaletteDivider()

                if entries.isEmpty {
                    if let scope = state.activeDevToolScope {
                        scopeTips(for: scope)
                    } else {
                        emptyState
                    }
                } else if state.isAtRoot {
                    entryList(entries: entries, flattenedItems: snapshot.flattenedItems)
                } else {
                    optionList(entries: entries)
                }

                if snapshot.isCurrencyContext {
                    CommandPaletteDivider()
                    let selectedEntry: PanelEntry? = entries.indices.contains(state.selectedIndex)
                        ? entries[state.selectedIndex]
                        : nil
                    footerBar(selectedEntry: selectedEntry)
                } else if !state.optionFooterEntries.isEmpty {
                    CommandPaletteDivider()
                    optionFooterBar
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Liquid Glass on macOS 26+; .thickMaterial on earlier systems; black in
        // Dark Mode. Driving the whole palette from one surface keeps the search
        // field, rows, and section headers visually consistent.
        .modifier(CommandPaletteSurface(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            if let pending = state.pendingConfirmation {
                confirmCard(pending.confirmation)
            }
        }
        // NSHostingView inherits the full-size panel's 32-point titlebar safe
        // area. Apply this outside the complete surface so the material and its
        // content expand together instead of moving only the inner stack.
        .ignoresSafeArea()
        .onChange(of: state.query) { _, _ in
            // Space trigger for the dev-tool scope badge (Tab is handled by the
            // window controller's key monitor). No-ops once a scope is active.
            state.absorbDevToolScopeIfNeeded()
            state.selectedIndex = 0
            state.refreshPortsIfNeeded()
        }
        .onChange(of: state.hidesRootSearchField) { _, hides in
            onSearchFieldActiveChange(!hides)
        }
        .focusEffectDisabled()
    }

    /// Raycast-style in-palette confirmation for a destructive action. The
    /// dimmed backdrop reads as modal; the window controller's key monitor maps
    /// Return → confirm and Esc → cancel while this is shown.
    private func confirmCard(_ confirmation: CommandPaletteConfirmation) -> some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { state.cancelConfirmation() }

            VStack(spacing: 14) {
                // Center the glyph across the full card width rather than its
                // intrinsic bounds — the triangle's left/right bearing otherwise
                // reads as slightly off-center. Tint matches the destructive
                // Kill button so the card has one coherent danger color.
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
                Text(confirmation.title)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity)
                Text(confirmation.message)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    confirmButton(L(.commandPaletteConfirmCancel), hintText: "Esc", tint: .secondary) {
                        state.cancelConfirmation()
                    }
                    confirmButton(confirmation.confirmLabel, hintSymbol: "return", tint: .red, action: onConfirm)
                }
                .padding(.top, 2)
            }
            .padding(22)
            .frame(maxWidth: 340)
            .adaptivePanelSurface(cornerRadius: 14)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(radius: 24, y: 8)
        }
    }

    private func confirmButton(_ title: String, hintText: String? = nil, hintSymbol: String? = nil,
                               tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 13, weight: .medium))
                keyHint(text: hintText, symbol: hintSymbol)
            }
            .foregroundStyle(tint == .secondary ? AnyShapeStyle(.primary) : AnyShapeStyle(tint))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint == .red ? Color.red.opacity(0.14) : Color.primary.opacity(0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// A small key-cap badge. Uses an SF Symbol (e.g. `return`) when given one —
    /// raw glyphs like "↵" carry odd font metrics that sit high in the badge —
    /// and a fixed minimum box so text and symbol hints center identically.
    @ViewBuilder
    private func keyHint(text: String?, symbol: String?) -> some View {
        Group {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 11, weight: .medium))
            } else if let text {
                Text(text).font(.system(size: 11, design: .rounded))
            }
        }
        .frame(minWidth: 16, minHeight: 15)
        .padding(.horizontal, 4).padding(.vertical, 1)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.primary.opacity(0.1)))
    }

    private var searchField: some View {
        HStack(spacing: 12) {
            if let scope = state.activeDevToolScope {
                scopeBadge(scope.badgeLabel)
            } else if let badge = state.argumentBadge {
                scopeBadge(badge)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            CommandPaletteSearchAnchor(
                text: state.query,
                placeholder: searchFieldPlaceholder,
                registerAnchor: registerSearchAnchor
            )
            .frame(maxWidth: .infinity)
            .frame(height: 27)
            Button {
                state.query = ""
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .opacity(state.query.isEmpty ? 0 : 1)
            .allowsHitTesting(!state.query.isEmpty)
            .accessibilityHidden(state.query.isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    /// Placeholder text: prompts for an argument or scoped conversion body when
    /// needed, otherwise the usual root / second-level search hint.
    private var searchFieldPlaceholder: String {
        if let title = state.argumentInputTitle {
            return title
        }
        if state.activeDevToolScope != nil {
            return L(.commandPaletteDevToolScopePlaceholder)
        }
        return L(state.isAtRoot ? .commandPaletteSearchPlaceholder : .commandPaletteOptionSearchPlaceholder)
    }

    /// The Raycast-style scope pill shown in place of the magnifying glass once a
    /// dev-tool keyword has been absorbed.
    private func scopeBadge(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.accentColor.opacity(0.18))
            )
            .fixedSize()
    }

    /// Raycast-style bottom chrome: the selected row's primary action on the left
    /// ("the footer title"), and an "更新汇率" refresh button on the right.
    private func footerBar(selectedEntry: PanelEntry?) -> some View {
        HStack(spacing: 8) {
            if let entry = selectedEntry {
                // Clickable, like Raycast: running it performs the selected row's
                // primary action (copy / open / toggle / …), same as pressing Return.
                Button { onSelect(entry) } label: {
                    HStack(spacing: 6) {
                        Text(primaryActionTitle(for: entry))
                            .font(.system(size: 12, weight: .medium))
                        keyHint(text: nil, symbol: "return")
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Button(action: onRefreshRates) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                    LocalizedText(.commandPaletteFooterRefreshRates)
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L(.commandPaletteFooterRefreshRates))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private var optionFooterBar: some View {
        HStack(spacing: 8) {
            Spacer()
            ForEach(state.optionFooterEntries) { entry in
                if case .paletteOption(let id) = entry.source,
                   let shortcut = state.option(id: id)?.footerShortcut {
                    Button { onSelect(entry) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: entry.symbol)
                            Text(entry.title)
                            keyHint(text: "⌘", symbol: nil)
                            keyHint(text: shortcut.uppercased(), symbol: nil)
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("\(entry.title) (⌘\(shortcut.uppercased()))")
                    .accessibilityLabel(entry.title)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    /// The primary action of `entry`, shown as the footer title (mirrors Raycast's
    /// "Open Command").
    private func primaryActionTitle(for entry: PanelEntry) -> String {
        switch entry.source {
        case .appShortcut, .installedApp, .quicklink, .quicklinkArgument:
            return L(.commandPaletteActionOpen)
        case .quicklinkTemplate:
            return L(.commandPaletteActionEnter)
        case .portRecord:
            return L(.commandPaletteActionQuit)
        case .calcResult, .devTool, .conversion:
            return L(.commandPaletteActionCopy)
        case .devToolScopeSuggestion:
            return L(.commandPaletteActionEnter)
        case .pluginRow(_, let descriptor):
            return descriptor.actionLabel ?? L(.commandPaletteActionSelect)
        case .paletteOption(let id):
            if let label = state.option(id: id)?.actionLabel { return label }
            if state.option(id: id)?.role == .destructive { return L(.commandPaletteActionQuit) }
            return L(.commandPaletteActionSelect)
        case .builtin(let item):
            if CommandPaletteExtensions.shared.isPageParent(item) {
                return L(.commandPaletteActionOpen)
            }
            switch item.kind {
            case .toggle: return L(.commandPaletteActionToggle)
            case .action: return L(.commandPaletteActionRun)
            case .submenu, .brightnessControl: return L(.commandPaletteActionEnter)
            case .hiddenHotkey: return L(.commandPaletteActionSelect)
            }
        }
    }

    /// The back-header title for the second-level view, or nil at levels that
    /// carry no header (root, and the badge-bearing argument-input modes).
    private var backHeaderTitle: String? {
        switch state.level {
        case .options(let optionsLevel): return optionsLevel.parentTitle
        case .detail(let detailLevel): return detailLevel.content.title
        case .list(let listLevel): return listLevel.title
        case .root, .argumentInput, .pluginArgumentInput, .customPage: return nil
        }
    }

    private var backHeader: some View {
        Button {
            state.popLevel()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                if let title = backHeaderTitle {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                }
                Spacer()
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 2)
        .help(L(.commandPaletteOptionBack))
    }

    /// The pushed markdown Detail: a loading placeholder, the rendered markdown,
    /// or an inline error — parsed with the system markdown parser (no
    /// third-party renderer). SwiftUI view internals are untested per repo
    /// convention; the loading/error state transitions are pinned at the state
    /// layer.
    @ViewBuilder
    private var detailView: some View {
        switch state.detailState {
        case .loading:
            VStack(spacing: 12) {
                Spacer()
                ProgressView()
                LocalizedText(.commandPalettePluginRowLoading)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)
        case .loaded(_, let markdown):
            VStack(spacing: 0) {
                loadedDetailScroll(markdown: markdown)
                if !state.detailActions.isEmpty {
                    CommandPaletteDivider()
                    HStack(spacing: 8) {
                        Spacer()
                        ForEach(state.detailActions, id: \.id) { action in
                            Button(action.label) { onDetailAction(action.id) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            }
        case .failed(_, let message):
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                retryButton(action: onRetryDetail)
                    .padding(.top, 4)
                Spacer()
            }
            .frame(maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)
            .padding(.horizontal, 40)
        case .none:
            EmptyView()
        }
    }

    /// The loaded Detail's scrollable document (markdown blocks + the
    /// load-more sentinel), extracted so the action bar can sit below it.
    private func loadedDetailScroll(markdown: String) -> some View {
        ScrollView {
                // Lazy so the bottom sentinel's `onAppear` fires only when the
                // user actually scrolls it into view (in a plain VStack every
                // child "appears" immediately, which would eagerly page in the
                // whole document).
                LazyVStack(alignment: .leading, spacing: 0) {
                    MarkdownBlocksView(blocks: MarkdownBlocks.blocks(from: markdown))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let cursor = state.detailMoreCursor {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        }
                        .padding(.vertical, 12)
                        // Identity per cursor: each appended chunk re-arms the
                        // sentinel, so it can trigger the next page when it is
                        // still (or again) visible.
                        .id(cursor)
                        .onAppear { onLoadDetailMore() }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .overlayScrollers()
            }
            .frame(minHeight: 320, maxHeight: .infinity)
            // Markdown links open through the environment so the controller can
            // scheme-guard the plugin-supplied URL and dismiss the palette.
            .environment(\.openURL, OpenURLAction { url in
                onOpenDetailLink(url)
                return .handled
            })
    }

    private func optionList(entries: [PanelEntry]) -> some View {
        ScrollViewReader { proxy in
            let selectedID: String? = entries.indices.contains(state.selectedIndex)
                ? entries[state.selectedIndex].id
                : nil
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(entries) { entry in
                        CommandPaletteRow(
                            entry: entry,
                            hyperFlags: state.hyperFlags,
                            isSelected: entry.id == selectedID,
                            option: optionForEntry(entry),
                            onSelect: { onSelect(entry) }
                        )
                        .id(entry.id)
                    }
                    if let cursor = state.listMoreCursor {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        }
                        .padding(.vertical, 10)
                        // Identity per cursor: each appended page re-arms the
                        // sentinel, so it can trigger the next page when it is
                        // still (or again) visible. Mirrors the Detail sentinel.
                        .id(cursor)
                        .onAppear { onLoadListMore() }
                    }
                    if state.listRetryAvailable {
                        HStack {
                            Spacer()
                            retryButton(action: onRetryList)
                            Spacer()
                        }
                        .padding(.vertical, 10)
                    }
                }
                .overlayScrollers()
            }
            .padding(.top, 8)
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 8) }
            .frame(minHeight: 320, maxHeight: .infinity)
            .onChange(of: state.selectedIndex) { _, newIndex in
                guard entries.indices.contains(newIndex) else { return }
                proxy.scrollTo(entries[newIndex].id)
            }
        }
    }

    /// The retry affordance shown on a failed Detail and below a failed pushed
    /// list's error row. Return triggers the same path via the key monitor.
    private func retryButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { LocalizedText(.commandPaletteRetry) } icon: {
                Image(systemName: "arrow.clockwise")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    /// Resolve the option backing a `.paletteOption` entry so the row can render
    /// its checkmark / destructive styling.
    private func optionForEntry(_ entry: PanelEntry) -> CommandPaletteOption? {
        guard case let .paletteOption(id) = entry.source else { return nil }
        return state.option(id: id)
    }

    private var emptyState: some View {
        VStack {
            Spacer()
            LocalizedText(.commandPaletteEmpty)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)
    }

    /// Shown in place of the generic empty state while a dev-tool scope is active
    /// but nothing has been typed yet — a usage hint plus a worked example.
    private func scopeTips(for scope: DevToolScope) -> some View {
        let hint = Self.scopeHint(for: scope)
        return VStack(spacing: 10) {
            Spacer()
            Image(systemName: "hammer")
                .font(.system(size: 32, weight: .regular))
                .foregroundStyle(.tertiary)
            Text(scope.badgeLabel)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.secondary)
            LocalizedText(hint.key)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(hint.example)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 320, maxHeight: .infinity)
        .padding(.horizontal, 40)
    }

    /// A localized one-line usage hint and a worked example for each scope.
    /// The example is data (not localized); the hint is a catalog key.
    static func scopeHint(for scope: DevToolScope) -> (key: L10n.Key, example: String) {
        switch scope {
        case .base64: return (.devToolTipBase64, "hello → aGVsbG8=")
        case .url: return (.devToolTipURL, "a b&c → a%20b%26c")
        case .md5: return (.devToolTipMD5, "abc → 900150983cd24fb0…")
        case .sha1: return (.devToolTipSHA1, "abc → a9993e364706816a…")
        case .sha256: return (.devToolTipSHA256, "abc → ba7816bf8f01cfea…")
        }
    }

    private func entryList(
        entries: [PanelEntry],
        flattenedItems: [CommandPaletteListItem]
    ) -> some View {
        ScrollViewReader { proxy in
            let selectedID: String? = entries.indices.contains(state.selectedIndex)
                ? entries[state.selectedIndex].id
                : nil

            ScrollView {
                // Deliberately flat — no `Section`/`pinnedViews`. Wrapping the
                // rows in `Section` makes SwiftUI's lazy layout re-traverse the
                // whole sectioned view list on EVERY scroll-wheel event
                // (~6.5 ms per event at ~260 rows, debug and release alike),
                // which saturates the main thread under a 120 Hz trackpad
                // event stream and causes intermittent dropped frames. A flat
                // ForEach with inline header rows costs ~0.5 ms steady-state.
                // The trade-off: headers scroll away with the content instead
                // of pinning (Raycast behaves the same way). Do not reintroduce
                // Section here without re-running a scroll-cost measurement.
                LazyVStack(spacing: 0) {
                    // Sentinel at the very top of the scroll content: keyboard
                    // navigation scrolls here when the selection returns to
                    // row 0 so the first section header is brought into view
                    // (scrolling to the row itself would leave the header
                    // clipped above the viewport).
                    Color.clear
                        .frame(height: 0)
                        .id("top-sentinel")
                    ForEach(flattenedItems) { item in
                        switch item {
                        case .header(_, let titleKey):
                            sectionHeader(titleKey: titleKey)
                        case .row(let entry):
                            CommandPaletteRow(
                                entry: entry,
                                hyperFlags: state.hyperFlags,
                                isSelected: entry.id == selectedID,
                                onSelect: { onSelect(entry) },
                                contextMenu: CommandPaletteAppRow(entry.source) == nil ? nil : {
                                    // Select first so the highlight stays on the
                                    // row the menu acts on.
                                    state.select(entryID: entry.id)
                                    return appMenu(entry) ?? NSMenu()
                                }
                            )
                        }
                    }
                }
                .overlayScrollers()
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 8) }
            .frame(minHeight: 320, maxHeight: .infinity)
            .onChange(of: state.selectedIndex) { _, newIndex in
                guard entries.indices.contains(newIndex) else { return }
                if newIndex == 0 {
                    proxy.scrollTo("top-sentinel")
                } else {
                    proxy.scrollTo(entries[newIndex].id)
                }
            }
            .onChange(of: state.scrollResetRevision) { _, _ in
                proxy.scrollTo("top-sentinel")
            }
        }
    }

    /// One row of the flattened root list: a section header or an entry. The
    /// list is deliberately built as a single `ForEach` over these instead of a
    /// `ForEach` of sections each holding a nested `ForEach` of rows. Rows and
    /// sections reorder as the query changes. With nested `ForEach`s, an entry
    /// that moved between section containers (when headers still repeated once
    /// per rank tier) kept its old rendering alive in the section it left, so
    /// the next selection change repainted only the new instance and the stale
    /// one stayed visibly selected — two highlighted rows. Flattening keeps
    /// every row in one identity space, where any move is an ordinary reorder.
    enum CommandPaletteListItem: Identifiable {
        case header(sectionID: String, titleKey: String)
        case row(PanelEntry)

        var id: String {
            switch self {
            case .header(let sectionID, _): return "header:\(sectionID)"
            case .row(let entry): return entry.id
            }
        }

        static func flatten(_ sections: [CommandPaletteSection]) -> [CommandPaletteListItem] {
            sections.flatMap { section in
                [.header(sectionID: section.id, titleKey: section.titleKey)]
                    + section.entries.map(CommandPaletteListItem.row)
            }
        }
    }

    private func sectionHeader(titleKey: String) -> some View {
        LocalizedText(raw: titleKey)
            .font(.system(size: 11, weight: .semibold))
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
            .tracking(0.6)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The palette's panel surface. In Dark Mode a black wash sits between the
/// glass and the content: bare dark glass lifts to mid gray over bright
/// windows, which washes out the dividers and secondary text. The wash stays
/// translucent enough for colors behind the palette to show through. Light Mode
/// keeps the plain glass and must not get even a clear background: any layer
/// under the content turns light Liquid Glass dark behind the black text.
private struct CommandPaletteSurface: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if colorScheme == .dark {
            content
                .background(
                    Color.black.opacity(0.75),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .adaptivePanelSurface(cornerRadius: cornerRadius)
        } else {
            content.adaptivePanelSurface(cornerRadius: cornerRadius)
        }
    }
}

/// The palette's hairline. The system separator is too faint on the Dark Mode
/// black surface, so Dark Mode draws a brighter line of the same thickness.
private struct CommandPaletteDivider: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .dark {
            Rectangle()
                .fill(Color.white.opacity(0.2))
                .frame(height: 1)
        } else {
            Divider().opacity(0.4)
        }
    }
}

private struct CommandPaletteRow: View {
    let entry: PanelEntry
    let hyperFlags: Int
    let isSelected: Bool
    var option: CommandPaletteOption? = nil
    let onSelect: () -> Void
    /// Native right-click menu, built at click time. Nil rows get no catcher
    /// view.
    var contextMenu: (() -> NSMenu)? = nil

    @State private var isHovering = false
    @State private var appIcon: NSImage?
    @State private var appIconPath: String?

    var body: some View {
        HStack(spacing: 12) {
            icon
                .frame(width: Self.iconSize, height: Self.iconSize)
            titleBlock
            Spacer()
            HStack(spacing: 4) {
                if let option, option.isChecked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                } else if let badge = pluginBadge {
                    Text(badge)
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.secondary.opacity(0.12))
                        )
                        .foregroundStyle(.secondary)
                } else {
                    if let panelBadge = builtinPanelBadge {
                        panelBadgeView(panelBadge)
                    }
                    if let hotkey = entry.hotkey {
                        ForEach(Array(hotkey.displayParts(hyperFlags: hyperFlags).enumerated()), id: \.offset) { _, part in
                            keycap(Text(part).font(.system(size: 12, design: .rounded)), lit: isSelected)
                        }
                    }
                }
                // Return commits the selected row; the hint marks which one.
                if isSelected {
                    keycap(Image(systemName: "return").font(.system(size: 11, weight: .medium)), lit: true)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(rowBackground)
        )
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .overlay {
            if let contextMenu {
                RightClickMenu(makeMenu: contextMenu)
            }
        }
        .onHoverSafe { isHovering = $0 }
        .onTapGesture(perform: onSelect)
        .task(id: iconPath) {
            guard let path = iconPath else {
                if appIcon != nil || appIconPath != nil {
                    appIconPath = nil
                    appIcon = nil
                }
                return
            }
            if AppIconCache.cached(path) != nil {
                return
            }
            appIconPath = path
            let loaded = await AppIconCache.icon(for: path)
            guard !Task.isCancelled, iconPath == path else { return }
            appIcon = loaded
        }
    }

    @ViewBuilder
    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.localizedTitle())
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(titleStyle)
                .lineLimit(1)
            if let subtitle = resolvedSubtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(subtitle)
            }
        }
    }

    @ViewBuilder
    private var icon: some View {
        if let request = entry.quicklinkIcon {
            // Favicons carry no transparent padding, so they keep the smaller
            // size inside the icon slot instead of filling it like app icons.
            // A link without one shows its symbol tile like any symbol row.
            QuicklinkIconView(request: request, size: Self.quicklinkIconSize) {
                symbolTile
            }
        } else if let path = iconPath {
            Group {
                if let resolved = currentAppIcon(for: path) {
                    Image(nsImage: resolved)
                        .resizable()
                        .interpolation(.high)
                } else {
                    Color.clear
                }
            }
        } else {
            symbolTile
        }
    }

    /// SF Symbols sit on a tile the size of an app icon, so symbol and app
    /// rows line up. The tile and glyph brighten with the row state; a toggle
    /// in its on-state fills the tile with the accent color, so the active
    /// state is visible right on the icon without a trailing switch.
    private var symbolTile: some View {
        let tile = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let pointSize = SymbolOpticalCentering.balancedPointSize(
            symbol: entry.symbol, pointSize: 14, side: 13.5, maxSide: 16
        )
        return Image(systemName: entry.symbol)
            .font(.system(size: pointSize))
            .foregroundStyle(glyphStyle)
            .opticallyCentered(symbol: entry.symbol, pointSize: pointSize)
            .frame(width: Self.iconSize, height: Self.iconSize)
            .background {
                if isToggleOn {
                    tile.fill(Color.accentColor)
                        .overlay {
                            if isSelected { tile.fill(Color.white.opacity(0.18)) }
                        }
                } else {
                    tile.fill(Color.primary.opacity(isSelected ? 0.15 : isHovering ? 0.09 : 0.06))
                        .overlay(tile.strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
                }
            }
    }

    /// Side length of the leading icon slot: an app icon or a symbol's tile.
    private static let iconSize: CGFloat = 26
    private static let quicklinkIconSize: CGFloat = 22

    /// Active toggles, including stay-open options, share the accent-filled tile.
    private var isToggleOn: Bool {
        if let option { return option.staysOpen && option.isChecked }
        if case .pluginRow(_, let descriptor) = entry.source { return descriptor.isChecked }
        return entry.kind == .toggle && entry.toggleState == true
    }

    /// Rows step down a level until hovered or selected, so the selected row
    /// stands out by brightness alone.
    private var titleStyle: AnyShapeStyle {
        if option?.role == .destructive { return AnyShapeStyle(.red) }
        return AnyShapeStyle(Color.primary.opacity(isSelected ? 1 : isHovering ? 0.92 : 0.8))
    }

    private var glyphStyle: AnyShapeStyle {
        if isToggleOn { return AnyShapeStyle(.white) }
        if isSelected { return AnyShapeStyle(.primary) }
        return isHovering ? AnyShapeStyle(Color.primary.opacity(0.75)) : AnyShapeStyle(.secondary)
    }

    /// One key of a shortcut, or the selected row's Return hint. Lit caps
    /// belong to the selected row.
    private func keycap(_ label: some View, lit: Bool) -> some View {
        label
            .foregroundStyle(lit ? AnyShapeStyle(Color.primary.opacity(0.92)) : AnyShapeStyle(.secondary))
            .frame(minWidth: 10, minHeight: 16)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(lit ? 0.16 : 0.07))
            )
    }

    /// A plugin row's declared trailing status chip (e.g. "开启" on a
    /// toggle-style row). Nil for every other row source and for empty text.
    private var pluginBadge: String? {
        guard case .pluginRow(_, let descriptor) = entry.source,
              let badge = descriptor.badge, !badge.isEmpty else { return nil }
        return badge
    }

    private var builtinPanelBadge: PluginPanelBadge? {
        guard case .builtin(let item) = entry.source,
              CommandPaletteExtensions.shared.isPageParent(item) else { return nil }
        return PluginRegistry.shared.panelRowBadge(for: item)
    }

    private func panelBadgeView(_ badge: PluginPanelBadge) -> some View {
        let foreground: Color
        let fill: Color
        switch badge.tone {
        case .critical:
            foreground = .red
            fill = Color.red.opacity(0.16)
        case .warning:
            foreground = .orange
            fill = Color.orange.opacity(0.16)
        case .neutral:
            foreground = .secondary
            fill = Color.secondary.opacity(0.14)
        }
        return Text(badge.text)
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule(style: .continuous).fill(fill))
    }

    private var resolvedSubtitle: String? {
        if case .builtin(let item) = entry.source,
           let pageSubtitle = CommandPaletteExtensions.shared.pageSubtitle(for: item) {
            return pageSubtitle
        }
        guard showsSubtitle else { return nil }
        return entry.subtitle
    }

    private func currentAppIcon(for path: String) -> NSImage? {
        if let cached = AppIconCache.cached(path) { return cached }
        guard appIconPath == path else { return nil }
        return appIcon
    }

    private var iconPath: String? {
        switch entry.source {
        case .appShortcut(let id):
            return PanelStore.shared.appShortcutPaths[id]
        case .installedApp(_, let path):
            return path
        case .builtin, .portRecord, .calcResult, .devTool, .devToolScopeSuggestion, .conversion, .paletteOption, .pluginRow, .quicklink, .quicklinkTemplate, .quicklinkArgument:
            return nil
        }
    }

    private var showsSubtitle: Bool {
        switch entry.source {
        case .portRecord, .calcResult, .devTool, .devToolScopeSuggestion, .conversion, .paletteOption, .pluginRow, .quicklink, .quicklinkTemplate, .quicklinkArgument: return true
        default: return false
        }
    }

    private var rowBackground: Color {
        if isSelected {
            return Color.primary.opacity(0.11)
        }
        if isHovering {
            return Color.primary.opacity(0.05)
        }
        return Color.clear
    }
}

/// Lays out `MarkdownBlocks` output as a modest styled document for the palette
/// Detail: headings, paragraphs, bulleted/numbered lists, code blocks,
/// thematic rules, blockquotes, and http(s) image previews. Deliberately not a
/// full renderer — inline styling (bold /
/// italic / inline-code / links) is carried by each block's `AttributedString`
/// and rendered by `Text`; block structure is what this view adds back.
private struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(text)
                .font(.system(size: Self.headingSize(level), weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, level <= 2 ? 4 : 1)
        case .paragraph(let text):
            Text(text)
                .font(.system(size: 14))
                .fixedSize(horizontal: false, vertical: true)
        case .listItem(let ordinal, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(ordinal.map { "\($0)." } ?? "•")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 16, alignment: .trailing)
                Text(text)
                    .font(.system(size: 14))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 6)
        case .codeBlock(let code):
            Text(code)
                .font(.system(size: 12.5, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
        case .thematicBreak:
            CommandPaletteDivider().padding(.vertical, 2)
        case .blockquote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.secondary.opacity(0.35))
                    .frame(width: 3)
                Text(text)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 1)
        case .image(let url):
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                case .failure:
                    // Keep the information reachable when loading fails: a
                    // tappable link in place of the preview.
                    Link(destination: url) {
                        Label(url.absoluteString, systemImage: "photo")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                case .empty:
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                        .frame(height: 120)
                        .overlay(ProgressView().controlSize(.small))
                @unknown default:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: 280, alignment: .leading)
        }
    }

    /// Heading point sizes, tapering h1→h6 down toward body size (14pt).
    private static func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 22
        case 2: return 18
        case 3: return 16
        case 4: return 15
        default: return 14
        }
    }
}
