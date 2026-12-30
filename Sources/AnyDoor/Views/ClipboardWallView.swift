import AppKit
import ClipboardHistory
import PluginInterface
import PluginSupport
import SwiftUI

/// The card-wall content: category tabs, a search field, a horizontal row of
/// cards, and a keyboard-hint footer.
struct ClipboardWallView: View {
    @Bindable var state: ClipboardWallState
    let onSelect: (ClipboardHistoryEntry, _ plain: Bool) -> Void
    let onToggleFavorite: (ClipboardHistoryEntry) -> Void
    /// Context-menu actions, injected by the window controller.
    let onEdit: (ClipboardHistoryEntry) -> Void
    let onCopy: (ClipboardHistoryEntry) -> Void
    let onPluginAction:
        @MainActor (
            NativePluginID,
            PluginClipboardAction,
            PluginClipboardPayload
        ) -> Void
    let onRevealInFinder: (ClipboardHistoryEntry) -> Void
    let onOpenFiles: (ClipboardHistoryEntry) -> Void
    let onSaveFiles: (ClipboardHistoryEntry) -> Void
    let onAssociateFile: (ClipboardHistoryEntry, UUID) -> Void
    let onReassociateFile: (ClipboardHistoryFileLocationSelection) -> Void
    let onSetFileLocationPaused: (ClipboardHistoryFileLocationSelection, Bool) -> Void
    let onRevealLinkedLocation: (URL) -> Void
    let onDelete: (ClipboardHistoryEntry) -> Void
    let onToggleTag: (ClipboardHistoryEntry, String) -> Void
    let onNewTag: (ClipboardHistoryEntry) -> Void
    let onIgnoreSource: (ClipboardHistoryEntry) -> Void
    let onTagDialogCommit: () -> Void
    let onTagDialogCancel: () -> Void
    /// The failed-search notice's Rebuild Search Index button.
    let onRebuildSearchIndex: () -> Void
    /// Publishes the search field to the controller so type-to-focus can make it
    /// first responder synchronously. No-op by default for previews/tests.
    var registerSearchField: (NSTextField?) -> Void = { _ in }

    /// Whether Return copies without pasting. The hints follow Settings live.
    @AppStorage(ClipboardPreferences.copyOnlyKey) private var copyOnly = false

    /// The most recent single tap, used to detect a double-click manually so
    /// selection fires instantly instead of waiting out SwiftUI's count:2
    /// disambiguation delay.
    ///
    /// Keyed by entry ID, not position: a capture landing while the wall is
    /// open shifts every index, and a second tap would then be matched against
    /// whichever card had moved into the first tap's slot.
    private struct TapRecord {
        let id: ClipboardHistoryEntryID
        let date: Date
    }
    @State private var lastTap: TapRecord?
    @FocusState private var tagFieldFocused: Bool

    /// ⌥-drag tab reordering. `tabFrames` tracks each capsule's frame in the
    /// row's named coordinate space; `dragStartFrames` snapshots them when a
    /// drag begins, and all drag math uses the snapshot — live frames would
    /// include the offsets the drag itself applies (a feedback loop). The
    /// array is not mutated until release: during the drag the dragged
    /// capsule follows the pointer via offset, the others shift aside toward
    /// the projected drop slot (`dropIndex`), and `onEnded` commits.
    @State private var tabFrames: [ClipboardWallCategory: CGRect] = [:]
    @State private var draggedTab: ClipboardWallCategory?
    @State private var dragStartFrames: [ClipboardWallCategory: CGRect] = [:]
    @State private var dragTranslation: CGFloat = 0
    @State private var dropIndex: Int?

    /// Flips true when the source-filter button is clicked, asking the AppKit
    /// anchor (see `SourceFilterMenuAnchor`) to pop the native menu.
    @State private var sourceMenuRequested = false

    private struct SourceOption: Identifiable, Equatable {
        let id: ClipboardHistorySourceID
        let bundleID: String?
        let name: String
        let count: Int
    }

    private var sourceOptions: [SourceOption] {
        state.presentation.sources.map { source in
            SourceOption(
                id: source.id,
                bundleID: source.bundleID,
                name: source.name,
                count: source.count
            )
        }
    }

    var body: some View {
        let items = state.items
        // Compute the source grouping once per body eval and thread it through;
        // it is O(n) over allItems, and the menu, trigger title, and the two
        // onChange dependencies below would otherwise each recompute it.
        let sources = sourceOptions
        return VStack(spacing: 10) {
            tabs(sources)
            if state.presentation.contentState == .loading {
                Spacer()
                ProgressView()
                Spacer()
            } else if state.presentation.contentState == .indexing {
                Spacer()
                LocalizedText(.clipboardIndexing)
                    .foregroundStyle(.secondary)
                ProgressView()
                Spacer()
            } else if state.showsUnavailableState {
                Spacer()
                LocalizedText(state.unavailableStateKey)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if state.offersSearchIndexRebuild {
                    // Mouse driven, like the paging sentinel's retry:
                    // Return keeps its paste meaning.
                    Button(action: onRebuildSearchIndex) {
                        LocalizedText(.clipboardSearchRebuildIndex)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(state.presentation.isRetryingSearchIndex)
                }
                Spacer()
            } else if items.isEmpty {
                Spacer()
                LocalizedText(state.emptyStateKey).foregroundStyle(.secondary)
                Spacer()
            } else {
                cards(items)
            }
            hints
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .task {
            // Restore the tab order before the first await: it depends on
            // nothing the reload fetches, and behind the reload a slow or
            // cancelled first load left the wall showing the default order
            // until the user closed and reopened it.
            state.setCategories(
                ClipboardCategoryOrder.apply(
                    to: ClipboardWallState.order(
                        tags: state.presentation.tags
                    )
                )
            )
            // A capture can commit after the wall opened (a copied image is
            // read, canonicalized, and published well after the copy), and the
            // user can keep copying while it stays open. Subscribe before the
            // first read so no change falls between the two, then follow the
            // store while, and only while, the wall is up.
            let changes = NotificationCenter.default.notifications(
                named: .clipboardHistoryV2DidMutate
            )
            await state.reload()
            for await _ in changes {
                await state.presentation.refreshForStoreChange()
            }
        }
        // The module announces nothing when a rebuild ends, so the wall
        // checks while, and only while, its query waits on one. The task
        // ends with the view, after the wall's slide-out.
        .task(id: state.isWaitingForSearchIndex) {
            guard state.isWaitingForSearchIndex else { return }
            await state.followSearchIndexRebuild()
        }
        // Only the selected card needs the ⌥↵ plain-text hint; probing it
        // here via `.plainTextPaste` avoids eager full-res `.hostAction`
        // materializations across all mounted cards.
        .task(id: selectedPlainTextTaskID) {
            guard let selected = state.selectedItem else { return }
            await state.presentation.ensurePlainTextEligibility(for: selected)
        }
        .onChange(of: state.presentation.tags) { _, newTags in
            state.setCategories(ClipboardCategoryOrder.apply(
                to: ClipboardWallState.order(tags: newTags)))
        }
        .onChange(of: sources.map(\.id)) { _, ids in
            if let selected = state.sourceFilterID, !ids.contains(selected) {
                state.clearSourceFilter()
            }
        }
        .onChange(of: state.query) { _, _ in
            state.queryTextDidChange()
        }
        .onChange(of: state.category) { _, _ in
            state.filtersDidChange()
        }
        .onChange(of: state.sourceFilterID) { _, _ in
            state.filtersDidChange()
        }
        // The ⌘K shortcut (handled by the window controller) bumps this token;
        // open the native source menu in response, when there is anything to filter.
        .onChange(of: state.sourceMenuOpenToken) { _, _ in
            if !sources.isEmpty { sourceMenuRequested = true }
        }
        .overlay { if state.tagDialog != nil { tagDialogOverlay } }
        .sheet(isPresented: Binding(
            get: { state.presentation.fileConflictEntryID != nil },
            set: { if !$0 { state.presentation.dismissFileConflict() } }
        )) {
            ClipboardFileConflictSheet(presentation: state.presentation)
        }
        .sheet(isPresented: Binding(
            get: { state.presentation.applicationUpdateSelection != nil },
            set: { if !$0 { state.presentation.dismissApplicationUpdate() } }
        )) {
            ClipboardApplicationUpdateSheet(presentation: state.presentation)
        }
        .focusEffectDisabled()
    }

    private func tabs(_ sources: [SourceOption]) -> some View {
        HStack(spacing: 8) {
            // Horizontal scroll so many custom tags can't push the search
            // field out of the window.
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Self.tabSpacing) {
                        ForEach(state.categories, id: \.self) { cat in
                            tabCapsule(cat)
                                .id(cat)
                        }
                    }
                    .coordinateSpace(name: Self.tabRowSpace)
                }
                // The lifted (scaled, shadowed) dragged capsule and the ⌥-mode
                // delete badges poke past the row's tight bounds; don't clip them.
                .scrollClipDisabled()
                .onChange(of: state.category) { _, new in
                    withAnimation { proxy.scrollTo(new) }
                }
                .onPreferenceChange(TabFramePreferenceKey.self) { frames in
                    MainThreadIsolation.run { tabFrames = frames }
                }
            }
            Spacer()
            sourceFilterMenu(sources)
            // A real, focusable field so an IME can compose CJK search text. The
            // controller toggles focus between this field (input mode) and card
            // navigation; see ClipboardWallWindowController.handle(_:).
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                WallSearchField(state: state, registerField: registerSearchField)
                    .frame(height: 18)
            }
            .frame(width: 160)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            // Clicking the box's chrome (the magnifier / padding, outside the
            // NSTextField itself) focuses the field too; the field consumes
            // clicks on itself before this gesture sees them.
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .onTapGesture { state.isSearchFocused = true }
        }
    }

    private func sourceFilterMenu(_ sources: [SourceOption]) -> some View {
        // A plain Button trigger styled like the old borderless menu label; the
        // dropdown itself is a native NSMenu popped by the background anchor.
        // Rationale: SwiftUI's `Menu` doesn't reliably render custom
        // `Image(nsImage:)` items on macOS, and `.popover` misbehaves inside
        // this borderless, non-activating floating panel. NSMenu renders the
        // real app icon (`NSMenuItem.image`), the native selection checkmark
        // (`NSMenuItem.state`), and auto-scrolls when taller than the screen.
        Button {
            sourceMenuRequested = true
        } label: {
            HStack(spacing: 3) {
                Label {
                    Text(sourceFilterTitle(sources)).lineLimit(1)
                } icon: {
                    SourceFilterLeadingIcon(sourceID: state.sourceFilterID)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        // Keep the trigger out of the keyboard focus chain so opening the wall
        // doesn't land a blue focus ring on it (the ring the tab row also avoids
        // by not using a Button); mouse clicks still open the menu.
        .focusable(false)
        .tint(.primary)
        .frame(maxWidth: 150)
        .disabled(sources.isEmpty)
        .help(L(.clipboardSourceFilterHelp))
        .background(
            SourceFilterMenuAnchor(
                requested: $sourceMenuRequested,
                allTitle: L(.clipboardSourceAll),
                options: sources,
                selectedSourceID: state.sourceFilterID,
                onSelect: { sourceID in
                    if let sourceID {
                        state.sourceFilterID = sourceID
                    } else {
                        state.clearSourceFilter()
                    }
                }
            )
        )
    }

    /// Leading icon for the source-filter trigger: the selected source's real
    /// app icon, or the generic "all sources" symbol when no source is filtered
    /// (or while the icon resolves / when the bundle ID maps to no installed
    /// app). Reads the warm `AppIconCache` synchronously first to avoid a flash.
    private struct SourceFilterLeadingIcon: View {
        let sourceID: ClipboardHistorySourceID?
        @State private var icon: NSImage?

        private var bundleID: String? {
            sourceID?.applicationBundleIdentifier
        }

        var body: some View {
            Group {
                if let bundleID, let image = icon ?? AppIconCache.cachedForBundle(bundleID) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 15, height: 15)
                } else if sourceID == .universalClipboard {
                    Image(systemName: "iphone.and.arrow.forward")
                } else if sourceID == .unknown {
                    Image(systemName: "questionmark.app")
                } else {
                    Image(systemName: "app.connected.to.app.below.fill")
                }
            }
            .task(id: sourceID) {
                guard let bundleID else { icon = nil; return }
                if let warm = AppIconCache.cachedForBundle(bundleID) {
                    icon = warm
                } else {
                    icon = await AppIconCache.icon(forBundleID: bundleID)
                }
            }
        }
    }

    /// Bridges a native `NSMenu` for the source filter into SwiftUI. The
    /// background `NSView` is only an anchor: when `requested` flips true it
    /// builds the menu (app icon per source via `NSMenuItem.image`, the active
    /// source marked with the native `.state` checkmark) and pops it just below
    /// the trigger button. NSMenu runs its own tracking loop, so it works
    /// reliably inside the wall's borderless, non-activating floating panel and
    /// auto-scrolls when there are more sources than fit on screen.
    private struct SourceFilterMenuAnchor: NSViewRepresentable {
        @Binding var requested: Bool
        let allTitle: String
        let options: [SourceOption]
        let selectedSourceID: ClipboardHistorySourceID?
        let onSelect: (ClipboardHistorySourceID?) -> Void

        func makeCoordinator() -> Coordinator { Coordinator() }

        func makeNSView(context: Context) -> NSView {
            let view = FlippedAnchorView()
            context.coordinator.anchor = view
            return view
        }

        func updateNSView(_ nsView: NSView, context: Context) {
            let coordinator = context.coordinator
            coordinator.allTitle = allTitle
            coordinator.options = options
            coordinator.selectedSourceID = selectedSourceID
            coordinator.onSelect = onSelect
            guard requested else { return }
            // Defer past the current view update before mutating state or
            // entering the menu's modal tracking loop.
            Task { @MainActor in
                requested = false
                coordinator.popUp()
            }
        }

        @MainActor
        final class Coordinator: NSObject {
            weak var anchor: NSView?
            var allTitle = ""
            var options: [SourceOption] = []
            var selectedSourceID: ClipboardHistorySourceID?
            var onSelect: (ClipboardHistorySourceID?) -> Void = { _ in }

            func popUp() {
                guard let anchor else { return }
                let menu = NSMenu()
                menu.autoenablesItems = false

                let all = NSMenuItem(title: allTitle, action: #selector(pickAll), keyEquivalent: "")
                all.target = self
                all.state = selectedSourceID == nil ? .on : .off
                menu.addItem(all)

                if !options.isEmpty { menu.addItem(.separator()) }
                for option in options {
                    let item = NSMenuItem(title: "\(option.name) (\(option.count))",
                                          action: #selector(pick(_:)),
                                          keyEquivalent: "")
                    item.target = self
                    item.representedObject = option.id
                    item.state = selectedSourceID == option.id ? .on : .off
                    item.image = Self.icon(for: option)
                    menu.addItem(item)
                }

                // The trigger sits at the bottom of the wall, so open the menu
                // upward — its bottom edge just above the button — matching the
                // old SwiftUI menu. `menu.size` is resolved once items are added;
                // in the flipped anchor's coordinates a negative y is above the
                // button's top edge.
                let menuHeight = menu.size.height
                menu.popUp(positioning: nil,
                           at: NSPoint(x: 0, y: -menuHeight - 4),
                           in: anchor)
            }

            /// A 16×16 app icon for the menu row. Prefers an icon already warmed
            /// by the cards (`AppIconCache`); on a miss it resolves synchronously
            /// — acceptable here since it only runs on click, not in a scrolling
            /// list. Falls back to a generic `app` symbol when the bundle ID maps
            /// to no installed app. Copies before resizing so the shared cached
            /// image (used at full size by the cards) is never mutated.
            private static func icon(for option: SourceOption) -> NSImage {
                guard let bundleID = option.bundleID else {
                    let symbol = option.id == .universalClipboard
                        ? "iphone.and.arrow.forward"
                        : "questionmark.app"
                    return NSImage(
                        systemSymbolName: symbol,
                        accessibilityDescription: option.name
                    ) ?? NSImage()
                }
                let resolved: NSImage
                if let warm = AppIconCache.cachedForBundle(bundleID) {
                    resolved = warm
                } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                    resolved = NSWorkspace.shared.icon(forFile: url.path)
                } else {
                    resolved = NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
                }
                let sized = (resolved.copy() as? NSImage) ?? resolved
                sized.size = NSSize(width: 16, height: 16)
                return sized
            }

            @objc private func pickAll() { onSelect(nil) }
            @objc private func pick(_ sender: NSMenuItem) {
                onSelect(sender.representedObject as? ClipboardHistorySourceID)
            }
        }
    }

    /// Flipped so the menu's drop point (`bounds.height`) is the button's bottom
    /// edge, giving a clean downward drop regardless of the host view geometry.
    private final class FlippedAnchorView: NSView {
        override var isFlipped: Bool { true }
    }

    private func sourceFilterTitle(_ sources: [SourceOption]) -> String {
        guard let selected = state.sourceFilterID else {
            return L(.clipboardSourceAll)
        }
        return sources.first { $0.id == selected }?.name
            ?? L(.clipboardSourceUnknown)
    }

    @ViewBuilder
    private func tabCapsule(_ cat: ClipboardWallCategory) -> some View {
        let active = state.category == cat
        let jiggling = reorderArmed && draggedTab != cat
        // A plain view + tap gesture, not a Button: the reorder drag must own
        // mouse tracking on the same surface, and a Button's own click
        // recognition competes with it (and brought a focus ring the row
        // doesn't want).
        HStack(spacing: 3) {
            if cat == .favorites {
                Image(systemName: "star.fill").font(.system(size: 8))
            }
            if let key = cat.titleKey {
                LocalizedText(key)
            } else if let id = cat.tagFilter {
                Text(state.presentation.tagTitle(id))
            }
        }
        .font(.caption)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(active ? Color.accentColor : Color.secondary.opacity(0.15),
                    in: Capsule())
        .foregroundStyle(active ? Color.white : Color.primary)
        // Edit-mode cue alongside the jiggle: a dashed outline on every
        // capsule while ⌥ is held, like a "cut here" marquee.
        .overlay {
            if reorderArmed {
                Capsule().strokeBorder(
                    Color.secondary.opacity(0.7),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 2.5])
                )
            }
        }
        .contentShape(Capsule())
        .onTapGesture { state.category = cat }
        .overlay {
            // Custom tags are managed from their own tab; builtins have no menu.
            // Return an empty menu while the dialog dimmer is up so right-clicks
            // can't stack a second dialog behind it.
            if let id = cat.tagFilter {
                RightClickMenu(makeMenu: { state.tagDialog == nil ? tagTabMenu(tagID: id) : NSMenu() })
            }
        }
        .background(GeometryReader { proxy in
            Color.clear.preference(key: TabFramePreferenceKey.self,
                                   value: [cat: proxy.frame(in: .named(Self.tabRowSpace))])
        })
        // Jiggle while ⌥ is held — the macOS "icons are movable now" signal.
        // Alternating sign keeps neighbors out of phase; the capsule being
        // dragged stays level under the pointer.
        .modifier(JiggleEffect(active: jiggling, amplitude: jiggleAmplitude(for: cat)))
        // After the rotation on purpose: the badge sits still (anchored to
        // the layout bounds) while the capsule wiggles underneath it.
        .overlay(alignment: .topTrailing) {
            // Launchpad-style delete badge on custom tags while ⌥-mode is
            // active. Routes into the existing confirm dialog, whose copy
            // tells the user the category's items are kept.
            if jiggling, let id = cat.tagFilter {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color(nsColor: .systemGray))
                    .background(Circle().fill(.background).padding(1))
                    .padding(2)
                    .contentShape(Circle())
                    .onTapGesture {
                        guard ClipboardTextWindow.shared.yieldToModal() else { return }
                        state.presentTagDialog(.confirmDelete(tagID: id))
                    }
                    .offset(x: 7, y: -7)
            }
        }
        .offset(x: capsuleOffset(cat))
        .scaleEffect(draggedTab == cat ? 1.08 : 1)
        .opacity(draggedTab == cat ? 0.85 : 1)
        .shadow(color: .black.opacity(draggedTab == cat ? 0.25 : 0), radius: 4, y: 1)
        .zIndex(draggedTab == cat ? 1 : 0)
        // Always attached; only a ⌥-initiated drag arms reordering (checked
        // in onChanged). High priority so it beats the tap once the pointer
        // actually moves; a plain click stays a tab switch. Mouse drags never
        // scroll an NSScrollView on macOS, so the row's scrolling is fine.
        .highPriorityGesture(reorderGesture(for: cat))
    }

    /// Whether ⌥-reorder mode is active (modifier held, no modal dialog up).
    private var reorderArmed: Bool {
        state.isReorderModifierHeld && state.tagDialog == nil
    }

    /// Swing direction by a stable per-category value, NOT the current index:
    /// a reorder changes indices mid-jiggle, and flipping a capsule's rotation
    /// target while its animation is running would kick the moved tab around.
    private func jiggleAmplitude(for cat: ClipboardWallCategory) -> Double {
        let scalarSum = cat.persistentID.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return scalarSum.isMultiple(of: 2) ? 3.2 : -3.2
    }

    /// Named coordinate space of the tab row's scrolled content; capsule
    /// frames and the reorder drag are both measured in it.
    private static let tabRowSpace = "wallTabRow"
    /// The tab row's HStack spacing; slot-shift math must match the layout.
    private static let tabSpacing: CGFloat = 8

    /// Launchpad-style wiggle driven by a private phase state, so the
    /// repeating animation is scoped to the rotation alone. Attaching
    /// `.animation(.repeatForever…, value:)` to the capsule instead would
    /// capture every animatable change that lands in the same update — at
    /// drag drop, the moved capsule's slide into its new slot — leaving it
    /// oscillating between its old and new positions indefinitely.
    private struct JiggleEffect: ViewModifier {
        let active: Bool
        /// Signed degrees; the sign staggers neighboring capsules' phase.
        let amplitude: Double
        @State private var phase = false

        func body(content: Content) -> some View {
            content
                .rotationEffect(.degrees(phase ? amplitude : 0))
                .onChange(of: active) { _, on in setPhase(on) }
                .onAppear { if active { setPhase(true) } }
        }

        private func setPhase(_ on: Bool) {
            if on {
                withAnimation(.easeInOut(duration: 0.13).repeatForever(autoreverses: true)) {
                    phase = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.1)) { phase = false }
            }
        }
    }

    private struct TabFramePreferenceKey: PreferenceKey {
        static let defaultValue: [ClipboardWallCategory: CGRect] = [:]
        static func reduce(value: inout [ClipboardWallCategory: CGRect],
                           nextValue: () -> [ClipboardWallCategory: CGRect]) {
            value.merge(nextValue()) { _, new in new }
        }
    }

    private func reorderGesture(for cat: ClipboardWallCategory) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.tabRowSpace))
            .onChanged { value in
                if draggedTab == nil {
                    // Only a ⌥-initiated drag arms reordering; a plain drag
                    // on the row is inert. Once armed it stays armed for the
                    // whole drag, even if ⌥ lifts mid-way.
                    guard reorderArmed else { return }
                    draggedTab = cat
                    dragStartFrames = tabFrames
                }
                guard draggedTab == cat else { return }
                // The capsule follows the pointer unanimated; only the slot
                // shifts of the other capsules animate.
                dragTranslation = value.translation.width
                let target = projectedDropIndex(for: cat)
                if target != dropIndex {
                    withAnimation(.snappy(duration: 0.18)) { dropIndex = target }
                }
            }
            .onEnded { _ in
                guard draggedTab == cat else { return }
                let committed = previewOrder()
                withAnimation(.snappy(duration: 0.18)) {
                    if let committed { state.setCategories(committed) }
                    draggedTab = nil
                    dragTranslation = 0
                    dropIndex = nil
                    dragStartFrames = [:]
                }
                if let committed { ClipboardCategoryOrder.save(committed) }
            }
    }

    /// Index the dragged tab would land at if released now: the number of
    /// other capsules whose (drag-start) midpoint lies left of the dragged
    /// capsule's current center.
    private func projectedDropIndex(for cat: ClipboardWallCategory) -> Int? {
        guard let frame = dragStartFrames[cat] else { return nil }
        let center = frame.midX + dragTranslation
        return state.categories.count { other in
            guard other != cat, let f = dragStartFrames[other] else { return false }
            return f.midX < center
        }
    }

    /// The tab order as it would be after dropping at `dropIndex`; nil while
    /// no drag is active or when the drop would change nothing.
    private func previewOrder() -> [ClipboardWallCategory]? {
        guard let dragged = draggedTab, let to = dropIndex,
              let from = state.categories.firstIndex(of: dragged) else { return nil }
        var order = state.categories
        order.remove(at: from)
        order.insert(dragged, at: min(to, order.count))
        return order != state.categories ? order : nil
    }

    /// Drag-time offsets: the dragged capsule follows the pointer; every
    /// other capsule shifts one slot toward the vacated side once the
    /// projected drop crosses it (±1 slot = the dragged capsule's width plus
    /// the row spacing, since that is the gap that moves).
    private func capsuleOffset(_ cat: ClipboardWallCategory) -> CGFloat {
        guard let dragged = draggedTab else { return 0 }
        if cat == dragged { return dragTranslation }
        guard let preview = previewOrder(),
              let oldIndex = state.categories.firstIndex(of: cat),
              let newIndex = preview.firstIndex(of: cat),
              let dragFrame = dragStartFrames[dragged]
        else { return 0 }
        return CGFloat(newIndex - oldIndex) * (dragFrame.width + Self.tabSpacing)
    }

    /// Rename / delete for a custom tag tab. Both open the in-wall dialog
    /// overlay (rendered by Task 6); deletion asks for confirmation because
    /// items lose their retention exemption.
    private func tagTabMenu(tagID: String) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(title: L(.clipboardTagRename), systemImage: "pencil") {
            // A floating text preview must not stay over the modal overlay,
            // but a dirty editor resolves its discard prompt first.
            guard ClipboardTextWindow.shared.yieldToModal() else { return }
            state.presentTagDialog(.rename(tagID: tagID),
                                   initialText: tagName(for: tagID))
        })
        menu.addItem(ClosureMenuItem(title: L(.clipboardTagDelete), systemImage: "trash") {
            guard ClipboardTextWindow.shared.yieldToModal() else { return }
            state.presentTagDialog(.confirmDelete(tagID: tagID))
        })
        return menu
    }

    private func cards(_ items: [ClipboardHistoryEntry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                // Eager on purpose. The render window below caps the child
                // count, so eager layout is affordable — and it is what makes
                // the geometry *trustworthy*: a lazy stack estimates the size
                // of any child it has disposed from the average of placed
                // ones, so at the tail of a deep history the huge leading pad
                // (off-screen, hence disposable) would be estimated at one
                // card's width, collapsing the content size under the
                // viewport — the wall visibly lurched and blanked near the
                // loaded tail. An eager HStack measures every child, always.
                HStack(spacing: 10) {
                    // Render only a window of cards around the selection and
                    // stand in for the rest with two exact-width spacers. Card
                    // geometry is fixed (230pt + 10pt spacing), so every
                    // in-window card sits at precisely the offset it would in
                    // the full layout: sliding the window never moves content
                    // under the viewport. Without the cap, every mounted card
                    // is re-evaluated on every selection step, and a deep
                    // history makes each wheel tick O(loaded).
                    let window = state.renderWindow
                    if window.lowerBound > 0 {
                        Color.clear
                            .frame(
                                width: CGFloat(window.lowerBound)
                                    * Self.cardSlot - Self.cardSpacing,
                                height: 1
                            )
                            // Pure geometry, not content: VoiceOver must not
                            // land on a pad standing in for off-window cards.
                            .accessibilityHidden(true)
                            .id(Self.leadingPadID)
                    }
                    // Straight over the slice: enumerating first copied a whole
                    // (index, entry) array on every body evaluation — including
                    // every arrow-key press — for no gain, since selection is an
                    // ID comparison and the ForEach key is the entry ID anyway.
                    ForEach(items[window], id: \.id) { item in
                        ClipboardCardView(
                            entry: item,
                            isSelected: item.id == state.selectedID,
                            presentation: state.presentation,
                            onToggleFavorite: { onToggleFavorite(item) },
                            // Select the card the user right-clicked so the
                            // action visibly applies to it.
                            onEdit: { state.select(item.id); onEdit(item) },
                            onCopy: { state.select(item.id); onCopy(item) },
                            onPluginAction: {
                                state.select(item.id)
                                onPluginAction($0, $1, $2)
                            },
                            onRevealInFinder: {
                                state.select(item.id); onRevealInFinder(item)
                            },
                            onOpenFiles: { state.select(item.id); onOpenFiles(item) },
                            onSaveFiles: { state.select(item.id); onSaveFiles(item) },
                            onAssociateFile: { state.select(item.id); onAssociateFile(item, $0) },
                            onReassociateFile: { state.select(item.id); onReassociateFile($0) },
                            onSetFileLocationPaused: { state.select(item.id); onSetFileLocationPaused($0, $1) },
                            onRevealLinkedLocation: onRevealLinkedLocation,
                            onToggleTag: { state.select(item.id); onToggleTag(item, $0) },
                            onNewTag: { state.select(item.id); onNewTag(item) },
                            onIgnoreSource: { state.select(item.id); onIgnoreSource(item) },
                            onDelete: { state.select(item.id); onDelete(item) },
                            menuSuppressed: { state.tagDialog != nil || state.presentation.hasFileActionSheet }
                        )
                        // Identify by the item's stable id (matching the ForEach
                        // key). A positional `.id(index)` here conflicts with the
                        // element-id ForEach and breaks diffing when the filtered
                        // set changes.
                        .id(item.id)
                        // Single tap selects immediately; a second tap on the
                        // same card within the system double-click interval
                        // pastes. Manual timing avoids the count:2 gesture delay.
                        .onTapGesture { handleTap(item) }
                    }
                    if window.upperBound < items.count {
                        Color.clear
                            .frame(
                                width: CGFloat(items.count - window.upperBound)
                                    * Self.cardSlot - Self.cardSpacing,
                                height: 1
                            )
                            .accessibilityHidden(true)
                            .id(Self.trailingPadID)
                    }
                    // The tail sentinel: the visible boundary of the loaded
                    // prefix, with manual load-more/retry affordances. Paging
                    // itself is driven by the selection approaching the tail
                    // (ClipboardWallState.shouldPrefetch) — never by this
                    // view's lifecycle.
                    pagingSentinel(state.presentation.pagingState)
                        .id(Self.sentinelID)
                }
                .padding(.vertical, 2)
            }
            // Follows the selected entry's position, not just its identity, so
            // a card that slides sideways under a prepended capture is
            // re-centred too. Resolved once here at the container level — the
            // O(N) lookup this costs is the one the cards no longer each pay.
            .onChange(of: state.selectedIndex) { _, new in
                guard let new, items.indices.contains(new) else { return }
                let target = items[new].id
                // Jump-to-ends scrolls instantly: animating across the whole
                // list would run a multi-frame scroll animation (CADisplayLink +
                // GPU compositing, and a layout pass as the offset sweeps past
                // cards). A direct jump gives instant feedback and skips that;
                // single steps still animate for visual continuity.
                if state.prefersInstantScroll {
                    proxy.scrollTo(target, anchor: .center)
                } else {
                    withAnimation { proxy.scrollTo(target, anchor: .center) }
                }
            }
        }
    }

    /// Identity of the tail sentinel. Stable across pages so appending never
    /// re-creates it, and a `String` so it cannot collide with the entry IDs
    /// the same row (and `ScrollViewReader`) addresses.
    private static let sentinelID = "wallPagingSentinel"

    /// Stable identities for the two render-window pads, so a window slide
    /// only resizes them instead of tearing them down.
    private static let leadingPadID = "wallLeadingPad"
    private static let trailingPadID = "wallTrailingPad"

    /// One card's footprint along the row: the card plus the stack
    /// spacing that follows it. The pad widths derive from this, and the
    /// arithmetic must stay exact — an off-window pad standing in for n cards
    /// spans n slots minus the one spacing the stack itself inserts.
    private static let cardSpacing: CGFloat = 10
    private static let cardSlot: CGFloat = 230 + cardSpacing

    /// Width of the sentinel card. Narrower than a real card (230pt) so it
    /// reads as chrome at the end of the row rather than as one more entry.
    private static let sentinelWidth: CGFloat = 132

    /// The boundary of the loaded prefix, rendered as the last element of the
    /// row so momentum scrolling always lands on a truthful answer instead of a
    /// silent stop: more history, a fetch in flight, a retryable failure, or the
    /// real end of this query's result set.
    @ViewBuilder
    private func pagingSentinel(
        _ pagingState: ClipboardHistoryPagingState
    ) -> some View {
        // Deliberately no automatic trigger anywhere on this view: a task
        // keyed to the loaded boundary re-fires after every append for as
        // long as the sentinel stays mounted — which, as the row's permanent
        // last element, is forever — and chain-loads the entire store. The
        // automatic path is the selection-driven prefetch in
        // ClipboardWallState; these are the manual affordances.
        Group {
            switch pagingState {
            case .moreAvailable:
                Button {
                    loadNextPage()
                } label: {
                    sentinelCard {
                        Image(systemName: "chevron.right.circle")
                            .font(.system(size: 18))
                        LocalizedText(.clipboardPagingLoadMore)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L(.clipboardPagingLoadMore))
            case .loading:
                sentinelCard {
                    ProgressView().controlSize(.small)
                    LocalizedText(.clipboardPagingLoading)
                }
            case .failed:
                // The loaded entries and the cursor survive a paging failure,
                // so a retry resumes from the same position rather than
                // reloading. No automatic trigger here: a failure that
                // reproduces would retry forever.
                Button {
                    loadNextPage()
                } label: {
                    sentinelCard {
                        Image(systemName: "exclamationmark.arrow.circlepath")
                            .font(.system(size: 18))
                        LocalizedText(.clipboardPagingRetry)
                            .multilineTextAlignment(.center)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L(.clipboardPagingRetryAction))
            case .complete:
                // Nothing is pending here, so this is a marker rather than an
                // affordance: a plain dimmed label, not another card competing
                // with the entries for attention.
                LocalizedText(.clipboardPagingEnd)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(width: 76, height: 230)
            }
        }
    }

    /// A card-shaped slot for the three pending paging states. The dashed
    /// border is what separates it from a real entry: same footprint, visibly
    /// not content.
    private func sentinelCard<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 8) { content() }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: Self.sentinelWidth, height: 230)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(
                        Color.secondary.opacity(0.35),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }

    /// Fire-and-forget page load for the sentinel's buttons, which need a
    /// synchronous action. `loadNextPage()` is single-flight, so a press
    /// landing on top of the automatic trigger (or a run of impatient
    /// presses) still issues one fetch.
    private func loadNextPage() {
        Task { await state.presentation.loadNextPage() }
    }

    private var selectedPlainTextTaskID: String? {
        state.selectedItem.map {
            state.presentation.materializationIdentity(for: $0)
        }
    }

    private var hints: some View {
        // The hint row stays centred, as it was before the count existed; the
        // count is an overlay pinned to the trailing edge so adding it never
        // shoves the hints off-centre.
        HStack(spacing: 16) {
            hint("←→", .clipboardHintSelect)
            hint("⌘←→", .clipboardHintJumpEnds)
            hint("⇥", .clipboardHintCategory)
            hint("⌘F", .clipboardHintSearch)
            hint("⌘K", .clipboardHintFilterSource)
            hint("⌥", .clipboardHintEditCategories)
            hint("↵", copyOnly ? .clipboardHintCopy : .clipboardHintPaste)
            if state.presentation.selectedSupportsPlainTextPaste {
                hint(
                    "⌥↵",
                    copyOnly ? .clipboardHintCopyPlain : .clipboardHintPastePlain
                )
            }
            hint("space", .clipboardHintPreview)
            hint("⌫", .clipboardHintDelete)
            hint("esc", .clipboardHintClose)
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .trailing) { loadedCount }
        .font(.caption2).foregroundStyle(.secondary)
    }

    /// How much of this query's result set is loaded. The pair is what makes
    /// the boundary legible ("100 of 2169" reads as "there is more"), and it
    /// follows the active query because both numbers are refreshed together
    /// whenever the presentation publishes a new prefix.
    ///
    /// The total is best-effort: when the count is unavailable only the loaded
    /// number is shown. A fabricated total would be exactly the lie the
    /// sentinel exists to remove. Zero is shown like any other number — a
    /// search that matched nothing has truthfully loaded 0 of 0.
    @ViewBuilder
    private var loadedCount: some View {
        // This is a formatted string rather than a `LocalizedText`, so read the
        // language preference here to keep the same observation dependency that
        // re-renders the rest of the footer when the user switches language.
        let _ = LocalizationManager.shared.preference
        let loaded = state.presentation.entries.count
        if let total = state.presentation.totalCount {
            Text(L(.clipboardPagingLoadedOfTotal, loaded, total))
                .monospacedDigit()
        } else {
            Text(L(.clipboardPagingLoaded, loaded))
                .monospacedDigit()
        }
    }

    private func hint(_ key: String, _ label: L10n.Key) -> some View {
        HStack(spacing: 4) { Text(key).bold(); LocalizedText(label) }
    }

    /// Select on the first tap; treat a quick second tap on the same card as a
    /// double-click and paste. Tapping a card also hands the keyboard back to
    /// card navigation — a card is not focusable, so without this the search
    /// field would keep the caret and arrows would move it instead of the
    /// selection.
    private func handleTap(_ item: ClipboardHistoryEntry) {
        state.isSearchFocused = false
        let now = Date()
        if let last = lastTap, last.id == item.id,
           now.timeIntervalSince(last.date) <= NSEvent.doubleClickInterval {
            lastTap = nil
            onSelect(item, false)
        } else {
            state.select(item.id)
            lastTap = TapRecord(id: item.id, date: now)
        }
    }

    /// Create / rename / delete-confirm card. Lives inside the wall window —
    /// an app-modal NSAlert would steal key status and trip the wall's
    /// resign-key dismissal.
    private var tagDialogOverlay: some View {
        ZStack {
            Color.black.opacity(0.25)
                .onTapGesture { onTagDialogCancel() }
            VStack(spacing: 12) {
                switch state.tagDialog {
                case .create(let entryID):
                    LocalizedText(.clipboardTagCreateTitle).font(.headline)
                    tagNameField
                    if ambiguousTagChoices.count > 1 {
                        LocalizedText(.clipboardTagChooseIdentity).font(.caption)
                        ForEach(ambiguousTagChoices, id: \.id) { tag in
                            Button(state.presentation.tagTitle(tag.id)) {
                                if let entry = state.presentation.entry(for: entryID),
                                   !entry.tagIDs.contains(tag.id) {
                                    onToggleTag(entry, tag.id)
                                }
                                onTagDialogCancel()
                            }
                        }
                    }
                case .rename:
                    LocalizedText(.clipboardTagRenameTitle).font(.headline)
                    tagNameField
                case .confirmDelete(let tagID):
                    Text(
                        L(
                            .clipboardTagDeletePrompt,
                            tagName(for: tagID)
                        )
                    )
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                case nil:
                    EmptyView()
                }
                HStack(spacing: 8) {
                    Button(action: onTagDialogCancel) { LocalizedText(.clipboardEditCancel) }
                    Button(action: onTagDialogCommit) {
                        LocalizedText(isDeleteDialog ? .clipboardActionDelete : .clipboardTagConfirm)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isAmbiguousCreate)
                }
            }
            .padding(20)
            .frame(width: 280)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var isDeleteDialog: Bool {
        if case .confirmDelete = state.tagDialog { return true }
        return false
    }

    private var ambiguousTagChoices: [ClipboardHistoryTagDefinition] {
        let name = state.tagDialogText.trimmingCharacters(in: .whitespacesAndNewlines)
        return state.presentation.tags.filter { $0.displayName == name }
    }

    private var isAmbiguousCreate: Bool {
        if case .create = state.tagDialog { return ambiguousTagChoices.count > 1 }
        return false
    }

    private var tagNameField: some View {
        TextField(L(.clipboardTagNamePlaceholder), text: $state.tagDialogText)
            .textFieldStyle(.roundedBorder)
            .focused($tagFieldFocused)
            .onAppear { tagFieldFocused = true }
            // The flag survives the dialog it belongs to, so without this the
            // second and every later dialog asks for focus it already claims,
            // SwiftUI sees no change, and the field opens dead to the keyboard.
            .onDisappear { tagFieldFocused = false }
    }

    private func tagName(for id: String) -> String {
        state.presentation.tags.first { $0.id == id }?.displayName ?? ""
    }
}
