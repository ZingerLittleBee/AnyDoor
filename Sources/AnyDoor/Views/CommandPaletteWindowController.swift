import AppKit
import Darwin
import OSLog
import QuartzCore
import SwiftUI
import PluginInterface
import PluginSupport
import ScriptPluginRuntime

@MainActor
final class CommandPaletteWindowController: NSWindowController, NSWindowDelegate {
    static let shared = CommandPaletteWindowController()
    private static let defaultPanelSize = CGSize(width: 680, height: 460)
    private static let paletteControlKeyCodes: Set<UInt16> = [125, 126, 36, 76, 48, 51, 53]
    private static let perfEnabled = ProcessInfo.processInfo.environment["ANYDOOR_PALETTE_PERF"] == "1"
    private static let perfLogger = Logger(subsystem: "dev.bybee.AnyDoor", category: "commandPalette.perf")
    private static let perfSignposter = OSSignposter(logger: perfLogger)
    private static let themedGroups: [(L10n.Key, Set<BuiltinItem>)] = BuiltinGroup.themedDefaultOrder.map {
        ($0.titleKey, $0.members)
    }
    private static let groupedBuiltinItems: Set<BuiltinItem> = themedGroups.reduce(into: Set<BuiltinItem>()) {
        $0.formUnion($1.1)
    }

    private struct SectionFingerprint: Equatable {
        let panelRevision: UInt64
        let quicklinkRevision: UInt64
        let appsRevision: UInt64
        let paletteServiceRevision: UInt64
        let extensionsRevision: UInt64
        let brightnessRevision: UInt64
        let localizationRevision: UInt64
    }

    @MainActor
    private final class PaletteOpenPerf {
        private let mode: String
        private let start: CFTimeInterval
        private let interval: OSSignpostIntervalState
        private var prepMs: Double = 0
        private var layoutMs: Double = 0
        private var orderMs: Double?
        private var focusMs: Double = 0
        private var paintMs: Double?
        private var settledMs: Double?
        private var didMutateSections = false
        private var emitted = false

        init(mode: String, start: CFTimeInterval) {
            self.mode = mode
            self.start = start
            self.interval = CommandPaletteWindowController.perfSignposter.beginInterval("PaletteOpen")
        }

        private func elapsedMs() -> Double {
            (CACurrentMediaTime() - start) * 1000
        }

        func markPrep() {
            prepMs = elapsedMs()
        }

        func markLayout() {
            layoutMs = elapsedMs()
        }

        func markOrder() {
            if orderMs == nil {
                orderMs = elapsedMs()
            }
        }

        func markFocus() {
            if orderMs == nil {
                orderMs = elapsedMs()
            }
            focusMs = elapsedMs()
        }

        func markPaint() {
            guard paintMs == nil else { return }
            paintMs = elapsedMs()
            emitIfReady()
        }

        func markSettled(didMutateSections: Bool) {
            guard settledMs == nil else { return }
            self.didMutateSections = didMutateSections
            settledMs = elapsedMs()
            emitIfReady()
        }

        func cancel() {
            emit(force: true)
        }

        private func emitIfReady() {
            guard paintMs != nil, settledMs != nil else { return }
            emit(force: false)
        }

        private func emit(force: Bool) {
            guard !emitted else { return }
            if !force && (paintMs == nil || settledMs == nil) { return }
            emitted = true
            CommandPaletteWindowController.perfSignposter.endInterval("PaletteOpen", interval)
            let orderValue = orderMs ?? -1
            let paintValue = paintMs ?? -1
            let settledValue = settledMs ?? -1
            let line = String(
                format: "palette_open mode=%@ t_prep_ms=%.3f t_layout_ms=%.3f t_order_ms=%.3f t_focus_ms=%.3f t_paint_ms=%.3f t_settled_ms=%.3f didMutateSections=%@",
                mode,
                prepMs,
                layoutMs,
                orderValue,
                focusMs,
                paintValue,
                settledValue,
                didMutateSections ? "true" : "false"
            )
            CommandPaletteWindowController.perfLogger.notice("\(line, privacy: .public)")
            fputs(line + "\n", stderr)
            fflush(stderr)
        }
    }

    private var state: CommandPaletteState?
    private var hostingView: CommandPaletteHostingView<CommandPalettePicker>?
    private let activationGate = CommandPaletteActivationGate()
    private let windowPlacement = CommandPaletteWindowPlacement()
    private let searchCoordinator = CommandPaletteSearchField.Coordinator()
    private var searchField: NSTextField?
    private weak var searchAnchor: CommandPaletteSearchAnchorView?
    private var keyMonitor: Any?
    private var isClosing = false
    private var isPresented = false
    private var isSyncingSearchField = false
    private var isApplyingPanelSize = false
    private var presentationID: UInt64 = 0
    private var hasOpenedOnce = false
    private var hasResumablePage = false
    private var previousApp: NSRunningApplication?
    private var restoresFocusOnClose = true
    private var cachedSectionFingerprint: SectionFingerprint?
    private var cachedSections: [CommandPaletteSection] = []
    private var stateAppliedFingerprint: SectionFingerprint?
    private var activePerf: PaletteOpenPerf?

    static func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: defaultPanelSize),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isMovableByWindowBackground = false
        // A fully clear NSPanel loses the active NSTextField's I-beam cursor on
        // macOS 26. A visually imperceptible alpha keeps AppKit's cursor rects
        // intact without changing the transparent rounded-window appearance.
        panel.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.001)
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isRestorable = false
        return panel
    }

    static func makeContentContainer(
        for window: NSWindow,
        hostingView: NSView,
        searchField: NSView
    ) -> NSView {
        let fullContentBounds = window.contentView?.bounds
            ?? NSRect(origin: .zero, size: window.frame.size)
        let contentView = NSView(frame: fullContentBounds)
        hostingView.frame = contentView.bounds
        hostingView.autoresizingMask = [.width, .height]
        contentView.addSubview(hostingView)
        contentView.addSubview(searchField, positioned: .above, relativeTo: hostingView)
        return contentView
    }

    private init() {
        let panel = Self.makePanel()
        super.init(window: panel)
        panel.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func prewarm() {
        guard hostingView == nil else { return }
        _ = ensureViewHierarchy(populateSections: true)
    }

    func toggle() {
        if window?.isVisible == true || activationGate.isWaiting {
            close()
        } else {
            show()
        }
    }

    func showArgumentInput(quicklinkID: UUID, title: String, link: String, openWithBundleID: String?) {
        show(initialMode: .argumentInput(
            quicklinkID: quicklinkID,
            title: title,
            link: link,
            openWithBundleID: openWithBundleID
        ))
    }

    func showPluginPage(parent: BuiltinItem, route: String?) {
        guard CommandPaletteExtensions.shared.isPageParent(parent),
              let page = CommandPaletteExtensions.shared.page(for: parent, route: route) else {
            return
        }
        if window?.isVisible == true, !isClosing, state != nil {
            presentCustomPageInVisibleWindow(parent: parent, route: route, page: page)
            window?.makeKeyAndOrderFront(nil)
        } else {
            show(initialMode: .pluginPage(parent: parent, route: route, page: page))
        }
    }

    func refreshPluginSurfaces() {
        guard let state, window?.isVisible == true else { return }
        if !state.isAtRoot {
            let hadCustomPage = state.customPageLevel != nil
            state.customPageLevel?.page.onDisappear?()
            state.popToRoot()
            if hadCustomPage {
                applyPanelSize(nil)
            }
            setSearchFieldActive(true)
        }
        let sections = collectSections()
        state.updateSections(
            sections,
            quicklinkTemplateCandidates: QuicklinkStore.shared.templateCandidates(),
            pluginRowSources: CommandPaletteExtensions.shared.rowSources
        )
        stateAppliedFingerprint = cachedSectionFingerprint
        state.selectedIndex = 0
        prewarmIcons(for: sections)
    }

    private enum InitialMode {
        case root
        case argumentInput(quicklinkID: UUID, title: String, link: String, openWithBundleID: String?)
        case pluginPage(parent: BuiltinItem, route: String?, page: PluginPalettePage)
    }

    private func ensureViewHierarchy(populateSections: Bool) -> CommandPaletteState {
        if let existingState = state, hostingView != nil, searchField != nil {
            return existingState
        }
        guard let window else {
            preconditionFailure("CommandPaletteWindowController requires a window")
        }

        let sections: [CommandPaletteSection]
        let appliedFingerprint: SectionFingerprint?
        if populateSections {
            sections = collectSections()
            appliedFingerprint = cachedSectionFingerprint
        } else {
            sections = []
            appliedFingerprint = nil
        }

        let pickerState = CommandPaletteState(
            sections: sections,
            hyperFlags: HyperKeyService.shared.hyperModifierFlags,
            quicklinkTemplateCandidates: QuicklinkStore.shared.templateCandidates()
        )
        self.state = pickerState
        self.stateAppliedFingerprint = appliedFingerprint

        searchCoordinator.onChange = { [weak self] text in
            guard let self, !self.isSyncingSearchField,
                  let state = self.state, state.query != text else { return }
            state.query = text
        }
        let field = CommandPaletteSearchField.make(coordinator: searchCoordinator)
        self.searchField = field

        let view = CommandPalettePicker(
            state: pickerState,
            onSelect: { [weak self] entry in
                self?.commit(entry)
            },
            appMenu: { [weak self] entry in
                self?.appMenu(for: entry)
            },
            onCancel: { [weak self] in
                self?.cancel()
            },
            onConfirm: { [weak self] in
                self?.confirmPending()
            },
            onRefreshRates: { [weak self] in
                self?.refreshRates()
            },
            onOpenDetailLink: { [weak self] url in
                self?.openDetailLink(url)
            },
            onLoadDetailMore: { [weak self] in
                self?.loadMoreDetail()
            },
            onLoadListMore: { [weak self] in
                self?.loadMoreList()
            },
            onDetailAction: { [weak self] actionID in
                self?.performDetailAction(actionID: actionID)
            },
            onRetryDetail: { [weak self] in
                self?.retryDetail()
            },
            onRetryList: { [weak self] in
                self?.retryList()
            },
            onSearchFieldActiveChange: { [weak self] active in
                self?.setSearchFieldActive(active)
            },
            makeCustomPageContext: { [weak self] in
                self?.makeCustomPageContext() ?? PluginPalettePageContext(
                    popPage: {},
                    closePalette: {},
                    setPreferredSize: { _ in }
                )
            },
            registerSearchAnchor: { [weak self] anchor, text, placeholder in
                self?.registerSearchAnchor(anchor, text: text, placeholder: placeholder)
            }
        )

        let host = CommandPaletteHostingView(rootView: view)
        host.onLayout = { [weak self] in self?.layoutSearchField() }
        self.hostingView = host

        let contentView = Self.makeContentContainer(
            for: window,
            hostingView: host,
            searchField: field
        )
        window.contentView = contentView
        host.layoutSubtreeIfNeeded()
        layoutSearchField()
        return pickerState
    }

    private func show(initialMode: InitialMode = .root) {
        guard window != nil else { return }
        let perfStart = Self.perfEnabled ? CACurrentMediaTime() : 0
        let wasCold = !hasOpenedOnce
        hasOpenedOnce = true
        activePerf?.cancel()
        activePerf = nil

        activationGate.cancel()
        removeKeyMonitor()
        presentationID &+= 1
        let session = presentationID
        isPresented = true

        let isArgumentInput: Bool
        if case .argumentInput = initialMode {
            isArgumentInput = true
        } else {
            isArgumentInput = false
        }

        let pickerState = ensureViewHierarchy(populateSections: !isArgumentInput)
        let currentHyperFlags = HyperKeyService.shared.hyperModifierFlags

        var resumeRepair: CommandPaletteState.ResumeRepair?
        let modeLabel: String

        if case .root = initialMode, consumeResumablePage(for: pickerState) {
            modeLabel = wasCold ? "cold" : "resume"
            pickerState.updateHyperFlags(currentHyperFlags)
            let fingerprint = currentSectionFingerprint()
            if stateAppliedFingerprint != fingerprint {
                let sections = collectSections()
                pickerState.updateSections(
                    sections,
                    quicklinkTemplateCandidates: QuicklinkStore.shared.templateCandidates(),
                    pluginRowSources: CommandPaletteExtensions.shared.rowSources
                )
                stateAppliedFingerprint = fingerprint
            }
            resumeRepair = pickerState.prepareForResume()
            syncSearchFieldText(pickerState.query)
            if let searchField {
                searchField.isHidden = pickerState.hidesRootSearchField
            }
        } else {
            hasResumablePage = false
            switch initialMode {
            case .root:
                modeLabel = wasCold ? "cold" : "warm"
                let fingerprint = currentSectionFingerprint()
                let needsSectionsUpdate = stateAppliedFingerprint != fingerprint
                let sections = needsSectionsUpdate ? collectSections() : nil
                let isAlreadyCleanRoot = pickerState.isAtRoot
                    && pickerState.query.isEmpty
                    && pickerState.selectedIndex == 0
                    && pickerState.activeDevToolScope == nil
                    && !pickerState.isConfirming
                if isAlreadyCleanRoot {
                    pickerState.updateHyperFlags(currentHyperFlags)
                    if let sections {
                        pickerState.updateSections(
                            sections,
                            quicklinkTemplateCandidates: QuicklinkStore.shared.templateCandidates(),
                            pluginRowSources: CommandPaletteExtensions.shared.rowSources
                        )
                        stateAppliedFingerprint = fingerprint
                    }
                } else {
                    pickerState.resetToRoot(
                        sections: sections,
                        hyperFlags: currentHyperFlags,
                        quicklinkTemplateCandidates: needsSectionsUpdate ? QuicklinkStore.shared.templateCandidates() : nil,
                        pluginRowSources: needsSectionsUpdate ? CommandPaletteExtensions.shared.rowSources : nil
                    )
                    if needsSectionsUpdate {
                        stateAppliedFingerprint = fingerprint
                    }
                }
                syncSearchFieldText("")
                if let searchField, searchField.isHidden {
                    searchField.isHidden = false
                }
            case .argumentInput(let quicklinkID, let title, let link, let openWithBundleID):
                modeLabel = "argumentInput"
                pickerState.enterFreshArgumentInput(
                    quicklinkID: quicklinkID,
                    title: title,
                    link: link,
                    openWithBundleID: openWithBundleID,
                    hyperFlags: currentHyperFlags
                )
                syncSearchFieldText("")
                if let searchField, searchField.isHidden {
                    searchField.isHidden = false
                }
            case .pluginPage(let parent, let route, let page):
                modeLabel = "pluginPage"
                let fingerprint = currentSectionFingerprint()
                if stateAppliedFingerprint != fingerprint {
                    let sections = collectSections()
                    pickerState.updateSections(
                        sections,
                        quicklinkTemplateCandidates: QuicklinkStore.shared.templateCandidates(),
                        pluginRowSources: CommandPaletteExtensions.shared.rowSources
                    )
                    stateAppliedFingerprint = fingerprint
                }
                pickerState.enterFreshCustomPage(
                    parent: parent,
                    route: route,
                    page: page,
                    hyperFlags: currentHyperFlags
                )
                syncSearchFieldText("")
                if let searchField {
                    searchField.isHidden = true
                }
            }
        }

        let perf = Self.perfEnabled ? PaletteOpenPerf(mode: modeLabel, start: perfStart) : nil
        activePerf = perf
        perf?.markPrep()

        hostingView?.layoutSubtreeIfNeeded()
        layoutSearchField()
        perf?.markLayout()

        restorePosition(targetSize: pickerState.customPageLevel?.page.preferredSize)
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != NSRunningApplication.current.processIdentifier {
            previousApp = front
        }
        restoresFocusOnClose = true

        let repair = resumeRepair
        activationGate.presentWhenActive(prepareForActivation: { [weak self, weak perf] in
            guard let self, self.presentationID == session else { return }
            self.window?.orderFrontRegardless()
            perf?.markOrder()
        }) { [weak self, weak pickerState, weak perf] in
            guard let self, self.presentationID == session,
                  let pickerState, self.state === pickerState else { return }
            self.installKeyMonitor()
            self.window?.makeKeyAndOrderFront(nil)
            if pickerState.hidesRootSearchField {
                self.setSearchFieldActive(false)
            } else {
                self.searchField?.isHidden = false
                self.layoutSearchField()
                self.focusSearchField()
            }
            perf?.markFocus()
            if let perf {
                CATransaction.setCompletionBlock { [weak perf] in
                    MainThreadIsolation.run { perf?.markPaint() }
                }
            }
            self.refreshSections(for: pickerState, session: session, perf: perf)
            if let repair {
                self.performResumeRepair(repair, session: session)
            } else if let custom = pickerState.customPageLevel {
                self.triggerCustomPageAppear(page: custom.page, token: custom.token, session: session)
            }
        }
    }

    private func consumeResumablePage(for state: CommandPaletteState) -> Bool {
        defer { hasResumablePage = false }
        guard hasResumablePage else { return false }
        return state.canResume(
            sourceExists: { CommandPaletteExtensions.shared.rowSource(for: $0) != nil },
            optionParentExists: { CommandPaletteExtensions.shared.isOptionParent($0) },
            pageParentExists: { CommandPaletteExtensions.shared.isPageParent($0) }
        )
    }

    private func syncSearchFieldText(_ text: String) {
        guard let searchField, searchField.stringValue != text else { return }
        isSyncingSearchField = true
        searchField.stringValue = text
        if let editor = searchField.currentEditor() as? NSTextView {
            editor.string = text
            editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }
        isSyncingSearchField = false
    }

    private func performResumeRepair(_ repair: CommandPaletteState.ResumeRepair, session: UInt64) {
        switch repair {
        case .reloadOptions(let parent, let selectedID, let generation):
            guard let state else { return }
            Task { [weak self, weak state] in
                let options = await CommandPaletteExtensions.shared.options(for: parent)
                guard let self, self.presentationID == session,
                      let state, self.state === state, self.window?.isVisible == true else { return }
                state.updateOptions(options, selectedID: selectedID, generation: generation)
            }
        case .reloadDetail(let sourceKey, let rowID, let title, let generation):
            resolveDetail(sourceKey: sourceKey, rowID: rowID, title: title, generation: generation, session: session)
        case .reloadList(let sourceKey, let listID, let generation):
            resolveList(sourceKey: sourceKey, listID: listID, generation: generation, session: session)
        case .appearCustomPage(_, let token, _):
            guard let custom = state?.customPageLevel, custom.token == token else { return }
            triggerCustomPageAppear(page: custom.page, token: token, session: session)
        }
    }

    private func refreshSections(
        for pickerState: CommandPaletteState,
        session: UInt64,
        perf: PaletteOpenPerf?
    ) {
        for registration in CommandPaletteExtensions.shared.rowSources {
            registration.source.reload()
        }
        CurrencyRatesService.shared.scheduleRefreshIfStale()
        Task { [weak self, weak pickerState, weak perf] in
            async let toggles: Void = PanelStore.shared.refreshToggles()
            async let appsChanged: Bool = InstalledAppsCatalog.shared.refreshIfNeeded()
            _ = await (toggles, appsChanged)

            guard let self,
                  self.presentationID == session,
                  let pickerState,
                  self.state === pickerState,
                  self.window?.isVisible == true
            else {
                perf?.markSettled(didMutateSections: false)
                return
            }

            let fingerprint = self.currentSectionFingerprint()
            var didMutate = false
            if self.stateAppliedFingerprint != fingerprint {
                let refreshed = self.collectSections()
                didMutate = pickerState.updateSections(
                    refreshed,
                    quicklinkTemplateCandidates: QuicklinkStore.shared.templateCandidates(),
                    pluginRowSources: CommandPaletteExtensions.shared.rowSources
                )
                self.stateAppliedFingerprint = fingerprint
                if didMutate {
                    self.prewarmIcons(for: refreshed)
                }
            }
            perf?.markSettled(didMutateSections: didMutate)
        }
    }

    private func registerSearchAnchor(
        _ anchor: CommandPaletteSearchAnchorView,
        text: String,
        placeholder: String
    ) {
        searchAnchor = anchor
        guard let searchField else { return }
        if searchField.placeholderString != placeholder {
            searchField.placeholderString = placeholder
        }
        syncSearchFieldText(text)
        layoutSearchField()
    }

    private func layoutSearchField() {
        guard let window, let contentView = window.contentView,
              let searchAnchor, let searchField, searchAnchor.window === window
        else { return }
        let frame = searchAnchor.convert(searchAnchor.bounds, to: contentView)
        guard frame.width > 0, frame.height > 0 else { return }
        guard searchField.frame != frame else { return }
        searchField.frame = frame
    }

    private func focusSearchField() {
        guard let window, window.isKeyWindow, let searchField else { return }
        guard window.makeFirstResponder(searchField) else { return }
        let end = (searchField.stringValue as NSString).length
        searchField.currentEditor()?.selectedRange = NSRange(location: end, length: 0)
    }

    /// Show or hide the overlaid AppKit search field around the Detail level.
    /// Detail has no text input, so its field is hidden and first responder is
    /// dropped (no stray caret); returning to a searchable level re-shows and
    /// refocuses it once SwiftUI has re-registered the anchor.
    private func setSearchFieldActive(_ active: Bool) {
        guard let searchField else { return }
        if active {
            searchField.isHidden = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.isVisible == true,
                      !(self.state?.hidesRootSearchField ?? false) else { return }
                self.layoutSearchField()
                self.focusSearchField()
            }
        } else {
            if let window,
               window.firstResponder === searchField || window.firstResponder === searchField.currentEditor() {
                window.makeFirstResponder(window)
            }
            searchField.isHidden = true
        }
    }

    /// Open a markdown link tapped inside the Detail pane. The URL is
    /// plugin-supplied, so it is confined to the `openURL` scheme allowlist
    /// (ADR-0009) before opening; either way the palette dismisses, mirroring a
    /// Row Action `openURL` commit.
    private func openDetailLink(_ url: URL) {
        guard ScriptOpenURLPolicy.allows(url) else {
            close()
            ToastPresenter.shared.show(.failure(L(.pluginsActionFailed)))
            return
        }
        close()
        NSWorkspace.shared.open(url)
    }

    private func prewarmIcons(for sections: [CommandPaletteSection]) {
        let pathsByID = PanelStore.shared.appShortcutPaths
        let entries = sections.flatMap(\.entries)
        AppIconCache.prewarm(entries.compactMap { entry in
            switch entry.source {
            case .installedApp(_, let path): return path
            case .appShortcut(let id): return pathsByID[id]
            case .builtin, .portRecord, .calcResult, .devTool, .devToolScopeSuggestion, .conversion, .paletteOption, .pluginRow, .quicklink, .quicklinkTemplate, .quicklinkArgument:
                return nil
            }
        })
        QuicklinkIconProvider.prewarm(entries.compactMap(\.quicklinkIcon))
    }

    private func currentSectionFingerprint() -> SectionFingerprint {
        SectionFingerprint(
            panelRevision: PanelStore.shared.revision,
            quicklinkRevision: QuicklinkStore.shared.revision,
            appsRevision: InstalledAppsCatalog.shared.revision,
            paletteServiceRevision: CommandPaletteService.shared.revision,
            extensionsRevision: CommandPaletteExtensions.shared.revision,
            brightnessRevision: DisplayBrightnessService.shared.revision,
            localizationRevision: LocalizationManager.shared.revision
        )
    }

    private func collectSections() -> [CommandPaletteSection] {
        let fingerprint = currentSectionFingerprint()
        if cachedSectionFingerprint == fingerprint {
            return cachedSections
        }
        let sections = buildSections()
        cachedSectionFingerprint = fingerprint
        cachedSections = sections
        return sections
    }

    private func buildSections() -> [CommandPaletteSection] {
        let store = PanelStore.shared
        let catalog = InstalledAppsCatalog.shared
        var sections: [CommandPaletteSection] = []

        let commands = store.topLevelEntries.filter { entry in
            guard case .builtin(let item) = entry.source else { return false }
            if CommandPaletteExtensions.shared.isPageParent(item) {
                return true
            }
            guard entry.isVisible else { return false }
            switch item.kind {
            case .toggle, .action:
                return true
            case .brightnessControl, .submenu:
                return CommandPaletteExtensions.shared.listsAtRoot(item)
            case .hiddenHotkey:
                return false
            }
        }

        var generalCommands: [PanelEntry] = []
        var groupedBuckets: [[PanelEntry]] = Array(repeating: [], count: Self.themedGroups.count)
        for entry in commands {
            guard case .builtin(let item) = entry.source else {
                generalCommands.append(entry)
                continue
            }
            if !Self.groupedBuiltinItems.contains(item) {
                generalCommands.append(entry)
                continue
            }
            for (index, group) in Self.themedGroups.enumerated() where group.1.contains(item) {
                groupedBuckets[index].append(entry)
                break
            }
        }

        let quicklinks = QuicklinkStore.shared.paletteEntries()
        let generalEntries = generalCommands + quicklinks
        if !generalEntries.isEmpty {
            sections.append(CommandPaletteSection(
                titleKey: .commandPaletteSectionCommands,
                entries: generalEntries
            ))
        }
        for (index, group) in Self.themedGroups.enumerated() {
            let entries = groupedBuckets[index]
            guard !entries.isEmpty else { continue }
            sections.append(CommandPaletteSection(titleKey: group.0, entries: entries))
        }

        let windowLayout = store.windowLayoutChildren.filter(\.isVisible)
        if !windowLayout.isEmpty {
            sections.append(CommandPaletteSection(
                titleKey: .commandPaletteSectionWindowLayout,
                entries: windowLayout
            ))
        }

        let uninstalledIDs = catalog.uninstalledShortcutIDs
        let bundleIDsByShortcut = store.appShortcutBundleIDs
        let appShortcuts = store.appShortcutChildren.filter { entry in
            guard entry.isVisible else { return false }
            guard case .appShortcut(let id) = entry.source else { return true }
            return !uninstalledIDs.contains(id)
        }
        let boundBundleIDs = Set(appShortcuts.compactMap { entry -> String? in
            guard case .appShortcut(let id) = entry.source else { return nil }
            return bundleIDsByShortcut[id]
        })

        let hiddenBundleIDs = Set(CommandPaletteService.shared.hiddenAppBundleIDs)
        let unboundOrder = Double(appShortcuts.count) * 100 + 1_000_000
        let installedExtras: [PanelEntry] = catalog.apps
            .filter { !boundBundleIDs.contains($0.bundleID) && !hiddenBundleIDs.contains($0.bundleID) }
            .enumerated()
            .map { offset, app in
                PanelEntry.paletteRow(
                    source: .installedApp(bundleID: app.bundleID, path: app.path),
                    displayOrder: unboundOrder + Double(offset),
                    title: app.displayName,
                    searchAliases: app.searchAliases,
                    symbol: "app.fill",
                    kind: .submenu
                )
            }

        let combined = appShortcuts + installedExtras
        if !combined.isEmpty {
            sections.append(CommandPaletteSection(
                titleKey: .commandPaletteSectionApplications,
                entries: combined
            ))
        }

        return sections
    }

    private static func sizedFrame(
        from currentFrame: NSRect,
        targetSize: CGSize?,
        visibleFrame: NSRect?
    ) -> NSRect {
        let desired = targetSize ?? defaultPanelSize
        var width = desired.width
        var height = desired.height
        if let visibleFrame {
            width = min(width, visibleFrame.width)
            height = min(height, visibleFrame.height)
        }
        var originX = currentFrame.midX - width / 2
        var originY = currentFrame.maxY - height
        if let visibleFrame {
            originX = min(max(originX, visibleFrame.minX), visibleFrame.maxX - width)
            originY = min(max(originY, visibleFrame.minY), visibleFrame.maxY - height)
        }
        return NSRect(x: originX.rounded(), y: originY.rounded(), width: width, height: height)
    }

    private func applyPanelSize(_ targetSize: CGSize?) {
        guard let window else { return }
        let currentFrame = window.frame
        let screen = window.screen
            ?? NSScreen.screens.first(where: { $0.visibleFrame.intersects(currentFrame) })
            ?? NSScreen.main
        let newFrame = Self.sizedFrame(
            from: currentFrame,
            targetSize: targetSize,
            visibleFrame: screen?.visibleFrame
        )
        guard window.frame != newFrame else { return }
        isApplyingPanelSize = true
        window.setFrame(newFrame, display: true)
        isApplyingPanelSize = false
    }

    private func restorePosition(targetSize: CGSize? = nil) {
        guard let window else { return }
        let screens = NSScreen.screens
        let baseSize = Self.defaultPanelSize
        let baseFrame: NSRect
        let screen: NSScreen?

        if let restoredFrame = windowPlacement.restoredFrame(
            windowSize: baseSize,
            visibleFrames: screens.map(\.visibleFrame)
        ), let matchedScreen = screens.first(where: { $0.visibleFrame.intersects(restoredFrame) }) {
            baseFrame = window.constrainFrameRect(restoredFrame, to: matchedScreen)
            screen = matchedScreen
        } else if let mainScreen = NSScreen.main {
            baseFrame = CommandPaletteWindowPlacement.defaultFrame(
                windowSize: baseSize,
                visibleFrame: mainScreen.visibleFrame
            )
            screen = mainScreen
        } else {
            return
        }

        let finalFrame = Self.sizedFrame(
            from: baseFrame,
            targetSize: targetSize,
            visibleFrame: screen?.visibleFrame
        )
        if window.frame != finalFrame {
            isApplyingPanelSize = true
            window.setFrame(finalFrame, display: false)
            isApplyingPanelSize = false
        }
    }

    private func savePosition() {
        guard !isApplyingPanelSize, let window, window.isVisible else { return }
        let frame = window.frame
        let normalizedOrigin = NSPoint(
            x: frame.midX - Self.defaultPanelSize.width / 2,
            y: frame.maxY - Self.defaultPanelSize.height
        )
        windowPlacement.save(origin: normalizedOrigin)
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let characters = event.charactersIgnoringModifiers
            let consumed = MainThreadIsolation.run {
                self?.handle(keyCode: keyCode, modifiers: modifiers, characters: characters) ?? false
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func handle(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String?) -> Bool {
        guard let window, window.isVisible, window.isKeyWindow else { return false }
        guard let state else { return false }

        // A confirmation card captures the keyboard: Return confirms, Esc cancels,
        // every other key is swallowed so nothing leaks into the search field.
        if state.isConfirming {
            switch keyCode {
            case 36, 76: confirmPending()
            case 53: state.cancelConfirmation()
            default: break
            }
            return true
        }

        if let custom = state.customPageLevel {
            let isComposing = window.hasIMEComposition
            if let handler = custom.page.handleKeyDown,
               handler(keyCode, modifiers, characters, isComposing) {
                return true
            }
            if keyCode == 53, !isComposing {
                leaveCustomPage()
                return true
            }
            return false
        }

        if let entry = state.optionFooterShortcut(
            characters: characters, modifiers: modifiers, isComposing: window.hasIMEComposition
        ) {
            commit(entry)
            return true
        }

        // ⌘K opens the selected application row's menu; on any other row the
        // key falls through to the search field.
        if keyCode == 40, modifiers == .command, !window.hasIMEComposition {
            return showAppMenuForSelection()
        }

        guard Self.paletteControlKeyCodes.contains(keyCode) else { return false }

        // While the input method is composing (marked text — e.g. typing
        // Chinese pinyin), every key belongs to the IME: Return commits the
        // composition, arrows navigate candidates, Esc cancels it. Pass the
        // event through so the field editor handles it instead of the palette.
        if window.hasIMEComposition { return false }

        switch keyCode {
        case 125:
            state.moveDown()
            return true
        case 126:
            state.moveUp()
            return true
        case 36, 76:
            // A failed drill-in maps Return to retry: a Detail has no rows to
            // commit, and a failed list's only row is the error placeholder.
            if state.detailRetryAvailable {
                retryDetail()
                return true
            }
            if state.listRetryAvailable {
                retryList()
                return true
            }
            if let entry = state.commitSelection() {
                commit(entry)
            }
            return true
        case 48: // Tab: absorb a bare keyword into a badge (dev-tool scope, else Quicklink argument).
            if state.isAtRoot {
                if !state.tryAbsorbDevToolScope() {
                    state.tryAbsorbQuicklinkKeyword()
                }
                return true // swallow Tab either way so focus doesn't jump
            }
            return false
        case 51: // Delete/Backspace: shed the scope badge / pop the second level
            if state.activeDevToolScope != nil, state.query.isEmpty {
                state.removeDevToolScope()
                return true
            }
            if !state.isAtRoot, state.query.isEmpty {
                state.popLevel()
                return true
            }
            return false // otherwise let the search field delete a character
        case 53: // Esc: clear a non-empty query first, then pop the second level / dismiss
            if state.handleEscape() == .dismiss {
                cancel()
            }
            return true
        default:
            return false
        }
    }

    private func commit(_ entry: PanelEntry) {
        if case let .builtin(item) = entry.source { PanelStore.shared.recordUse(of: item) }
        switch CommandPaletteCommitIntent.classify(entry.source) {
        case .drillIntoOptions(let item):
            let session = presentationID
            Task { @MainActor [weak self] in
                guard let self else { return }
                let options = await CommandPaletteExtensions.shared.options(for: item)
                guard self.presentationID == session,
                      let state = self.state, self.window?.isVisible == true else { return }
                if let options {
                    state.enterOptions(parentTitle: L(item.titleKey), options, parent: item)
                } else {
                    self.close()
                }
            }
        case .pushPluginPage(let parent, let route):
            enterPluginPage(parent: parent, route: route)
        case .runOrConfirmOption(let id):
            guard let state, let option = state.option(id: id) else { close(); return }
            if let confirmation = option.confirmation {
                state.requestConfirmation(confirmation, perform: option.perform)
            } else if option.staysOpen {
                Task { await state.performOptionKeepingOpen(id: id) }
            } else {
                close()
                Task { await option.perform() }
            }
        case .confirmPortKill(let record):
            let confirmation = CommandPaletteOptions.portKillConfirmation(for: record)
            state?.requestConfirmation(confirmation) {
                let result = await PortInventory.shared.kill(pid: record.pid)
                ToastPresenter.shared.show(
                    CommandPalettePortKillToast.style(for: record, result: result)
                )
            }
        case .enterDevToolScope(let scope):
            state?.enterDevToolScope(scope)
        case .enterQuicklinkArgument(let id):
            guard let quicklink = QuicklinkStore.shared.quicklink(id: id) else { close(); return }
            state?.enterArgumentInput(
                quicklinkID: id,
                title: quicklink.displayName,
                link: quicklink.link,
                openWithBundleID: quicklink.openWithBundleID,
                keyword: quicklink.keyword
            )
        case .launchAppShortcut(let id):
            close()
            if let bundleID = PanelStore.shared.appShortcutBundleIDs[id],
               let path = PanelStore.shared.appShortcutPaths[id] {
                AppSwitcher.toggle(bundleID: bundleID, appPath: path)
            } else if let binding = PanelStore.shared.binding(id: id) {
                AppSwitcher.toggle(bundleID: binding.appBundleID, appPath: binding.appPath)
            }
        case .launchApp(let bundleID, let path):
            close()
            AppSwitcher.toggle(bundleID: bundleID, appPath: path)
        case .toggleBuiltin(let item):
            close()
            Task { await PanelStore.shared.toggle(item) }
        case .runBuiltin(let item):
            close()
            Task { await PanelStore.shared.run(item) }
        case .copyToClipboard(let text, let toast):
            close()
            ClipboardSelfWrites.write(string: text)
            switch toast {
            case .calc(let display):
                ToastPresenter.shared.show(.success(L(.toastCalcCopied, display)))
            case .generic:
                ToastPresenter.shared.show(.success(L(.toastCopiedToClipboard)))
            }
        case .pluginRowStayOpen(let sourceKey, let rowID):
            guard let source = CommandPaletteExtensions.shared.rowSource(for: sourceKey) else { return }
            Task { [weak self] in
                await source.performRow(id: rowID)
                self?.refreshVisibleRows()
            }
        case .pluginRowCloseThenAct(let sourceKey, let rowID):
            close()
            guard let source = CommandPaletteExtensions.shared.rowSource(for: sourceKey) else { return }
            Task { await source.performRow(id: rowID) }
        case .pluginRowPushDetail(let sourceKey, let rowID, let title):
            pushPluginDetail(sourceKey: sourceKey, rowID: rowID, title: title)
        case .pluginRowPushList(let sourceKey, let listID, let title):
            pushPluginList(sourceKey: sourceKey, listID: listID, title: title)
        case .pluginRowEnterArgument(let sourceKey, let rowID, let title):
            state?.enterPluginArgumentInput(sourceKey: sourceKey, rowID: rowID, title: title)
        case .pluginRowRunArgument(let sourceKey, let rowID, let argument):
            close()
            guard let source = CommandPaletteExtensions.shared.rowSource(for: sourceKey) else { return }
            Task { await source.performRow(id: rowID, argument: argument) }
        case .noAction:
            // A loading placeholder / inline error row: keep the palette open.
            break
        case .openURL(let url):
            close()
            guard let parsed = URL(string: url) else { return }
            NSWorkspace.shared.open(parsed)
        case .openURLRejected:
            close()
            ToastPresenter.shared.show(.failure(L(.pluginsActionFailed)))
        case .openQuicklink(let id):
            close()
            guard let quicklink = QuicklinkStore.shared.quicklink(id: id) else { return }
            QuicklinkOpener.shared.open(quicklink)
        case .openQuicklinkArgument(let id, let argument):
            close()
            guard let quicklink = QuicklinkStore.shared.quicklink(id: id) else { return }
            QuicklinkOpener.shared.open(quicklink, argument: argument)
        case .dismiss:
            close()
        }
    }

    /// An application row's context menu, shared by right-click and ⌘K. The
    /// app's state (running, trashable) is read when the menu opens.
    private func appMenu(for entry: PanelEntry) -> NSMenu? {
        guard let context = CommandPaletteAppContext.resolve(entry) else { return nil }
        return CommandPaletteAppMenu.make(for: context) { [weak self] action in
            self?.performAppAction(action, entry: entry, context: context)
        }
    }

    private func showAppMenuForSelection() -> Bool {
        guard let state, state.isAtRoot, let entry = state.commitSelection(),
              CommandPaletteAppRow(entry.source) != nil else { return false }
        let session = presentationID
        Task { @MainActor [weak self] in
            guard let self, self.presentationID == session, self.state === state,
                  let contentView = self.window?.contentView,
                  let menu = self.appMenu(for: entry) else { return }
            let size = menu.size
            let inset: CGFloat = 12
            let origin = NSPoint(
                x: contentView.bounds.maxX - size.width - inset,
                y: contentView.isFlipped ? contentView.bounds.maxY - size.height - inset : size.height + inset
            )
            menu.popUp(positioning: nil, at: origin, in: contentView)
        }
        return true
    }

    /// Opening, revealing, copying, hiding, and quitting close the palette
    /// first, like opening the app. Force Quit and Move to Trash stay open on
    /// the confirmation card, which closes it on confirm.
    private func performAppAction(
        _ action: CommandPaletteAppAction,
        entry: PanelEntry,
        context: CommandPaletteAppContext
    ) {
        switch action {
        case .open:
            commit(entry)
        case .revealInFinder:
            close()
            NSWorkspace.shared.activateFileViewerSelecting([context.url])
        case .showPackageContents:
            close()
            NSWorkspace.shared.activateFileViewerSelecting([context.url.appendingPathComponent("Contents")])
        case .copyPath:
            close()
            ClipboardSelfWrites.write(string: context.path)
            ToastPresenter.shared.show(.success(L(.toastCopiedToClipboard)))
        case .copyBundleID:
            close()
            ClipboardSelfWrites.write(string: context.bundleID)
            ToastPresenter.shared.show(.success(L(.toastCopiedToClipboard)))
        case .assignHotkey:
            // Settings takes focus next, so don't hand it back to the app the
            // palette came from on the way out.
            restoresFocusOnClose = false
            close()
            assignHotkey(for: context)
        case .hideFromPalette:
            close()
            CommandPaletteService.shared.hideApp(bundleID: context.bundleID)
            ToastPresenter.shared.show(.success(L(.toastAppHidden, context.displayName)))
        case .quit:
            close()
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: context.bundleID) {
                app.terminate()
            }
        case .forceQuit:
            let confirmation = CommandPaletteConfirmation(
                title: L(.commandPaletteAppForceQuitConfirmTitle, context.displayName),
                message: L(.commandPaletteAppForceQuitConfirmMessage),
                confirmLabel: L(.commandPaletteAppForceQuitConfirmButton)
            )
            state?.requestConfirmation(confirmation) {
                let apps = NSRunningApplication.runningApplications(withBundleIdentifier: context.bundleID)
                guard !apps.isEmpty else { return }
                let terminated = apps.map { $0.forceTerminate() }.allSatisfy { $0 }
                ToastPresenter.shared.show(terminated
                    ? .success(L(.toastAppForceQuitSuccess, context.displayName))
                    : .failure(L(.toastAppForceQuitFailed, context.displayName)))
            }
        case .moveToTrash:
            let confirmation = CommandPaletteConfirmation(
                title: L(.commandPaletteAppMoveToTrashConfirmTitle, context.displayName),
                message: L(.commandPaletteAppMoveToTrashConfirmMessage),
                confirmLabel: L(.commandPaletteAppMoveToTrashConfirmButton)
            )
            state?.requestConfirmation(confirmation) {
                let url = context.url
                let moved = await Task.detached {
                    (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil
                }.value
                guard moved else {
                    ToastPresenter.shared.show(.failure(L(.toastAppTrashFailed, context.displayName)))
                    return
                }
                InstalledAppsCatalog.shared.removeApp(bundleID: context.bundleID, path: context.path)
                ToastPresenter.shared.show(.success(L(.toastAppTrashSuccess, context.displayName)))
            }
        }
    }

    /// Opens the Panel pane recording the app's hotkey, adding the app as an
    /// app shortcut first when it is a scanned app.
    private func assignHotkey(for context: CommandPaletteAppContext) {
        let shortcutID: UUID?
        switch context.row {
        case .appShortcut(let id):
            shortcutID = id
        case .installedApp:
            shortcutID = PanelStore.shared.addAppShortcut(
                appBundleID: context.bundleID,
                appName: context.displayName,
                appPath: context.path
            )
        }
        guard let shortcutID else { return }
        SettingsOpener.shared.tryOpenRecordingHotkey(forAppShortcut: shortcutID)
    }

    private func makeCustomPageContext() -> PluginPalettePageContext {
        PluginPalettePageContext(
            popPage: { [weak self] in
                self?.leaveCustomPage()
            },
            closePalette: { [weak self] in
                self?.close()
            },
            setPreferredSize: { [weak self] size in
                self?.applyPanelSize(size)
            }
        )
    }

    private func enterPluginPage(parent: BuiltinItem, route: String?) {
        guard CommandPaletteExtensions.shared.isPageParent(parent),
              let page = CommandPaletteExtensions.shared.page(for: parent, route: route) else {
            close()
            return
        }
        presentCustomPageInVisibleWindow(parent: parent, route: route, page: page)
    }

    private func presentCustomPageInVisibleWindow(parent: BuiltinItem, route: String?, page: PluginPalettePage) {
        guard let state else { return }
        if let previous = state.customPageLevel {
            previous.page.onDisappear?()
            state.replaceCustomPage(parent: parent, route: route, page: page)
        } else {
            state.enterCustomPage(parent: parent, route: route, page: page)
        }
        setSearchFieldActive(false)
        applyPanelSize(page.preferredSize)
        triggerCustomPageAppear(page: page, token: state.customPageLevel?.token, session: presentationID)
    }

    private func leaveCustomPage() {
        guard let state, let custom = state.customPageLevel else { return }
        custom.page.onDisappear?()
        state.popLevel()
        applyPanelSize(state.customPageLevel?.page.preferredSize)
        if !state.hidesRootSearchField {
            setSearchFieldActive(true)
        }
    }

    private func triggerCustomPageAppear(page: PluginPalettePage, token: UUID?, session: UInt64) {
        guard let onAppear = page.onAppear else { return }
        Task { @MainActor [weak self] in
            guard let self, self.presentationID == session,
                  self.state?.customPageLevel?.token == token,
                  self.window?.isVisible == true else { return }
            await onAppear()
        }
    }

    private func pushPluginDetail(sourceKey: PluginRowSourceKey, rowID: String, title: String) {
        guard let generation = state?.enterDetail(sourceKey: sourceKey, rowID: rowID, title: title) else { return }
        resolveDetail(sourceKey: sourceKey, rowID: rowID, title: title, generation: generation, session: presentationID)
    }

    private func resolveDetail(
        sourceKey: PluginRowSourceKey,
        rowID: String,
        title: String,
        generation: Int,
        session: UInt64
    ) {
        guard let source = CommandPaletteExtensions.shared.rowSource(for: sourceKey) else {
            state?.updateDetail(.failed(title: title, message: L(.commandPaletteDetailFailed)), generation: generation)
            return
        }
        Task { @MainActor [weak self] in
            let result = await source.loadDetail(id: rowID, cursor: nil)
            guard let self, self.presentationID == session,
                  let state = self.state, self.window?.isVisible == true else { return }
            switch result {
            case .markdown(let markdown, let more, let actions):
                state.updateDetail(
                    .loaded(title: title, markdown: markdown),
                    more: more, actions: actions, generation: generation)
            case .failure(let message):
                state.updateDetail(.failed(title: title, message: message), generation: generation)
            case nil:
                state.updateDetail(.failed(title: title, message: L(.commandPaletteDetailFailed)), generation: generation)
            }
        }
    }

    private func performDetailAction(actionID: String) {
        guard let state, let request = state.beginDetailAction() else { return }
        let title = state.detailState?.title ?? ""
        guard let source = CommandPaletteExtensions.shared.rowSource(for: request.sourceKey) else {
            state.updateDetail(.failed(title: title, message: L(.commandPaletteDetailFailed)), generation: request.generation)
            return
        }
        let session = presentationID
        Task { @MainActor [weak self] in
            let result = await source.loadDetailAction(id: request.rowID, actionID: actionID)
            guard let self, self.presentationID == session,
                  let state = self.state, self.window?.isVisible == true else { return }
            switch result {
            case .markdown(let markdown, let more, let actions):
                state.updateDetail(
                    .loaded(title: title, markdown: markdown),
                    more: more, actions: actions, generation: request.generation)
            case .failure(let message):
                state.updateDetail(.failed(title: title, message: message), generation: request.generation)
            case nil:
                state.updateDetail(.failed(title: title, message: L(.commandPaletteDetailFailed)), generation: request.generation)
            }
        }
    }

    private func retryDetail() {
        guard let request = state?.retryDetail() else { return }
        resolveDetail(
            sourceKey: request.sourceKey, rowID: request.rowID,
            title: request.title, generation: request.generation, session: presentationID)
    }

    private func loadMoreDetail() {
        guard let state, let request = state.beginDetailMore() else { return }
        guard let source = CommandPaletteExtensions.shared.rowSource(for: request.sourceKey) else {
            state.failDetailMore(generation: request.generation, document: request.document)
            return
        }
        let session = presentationID
        Task { @MainActor [weak self] in
            let result = await source.loadDetail(id: request.rowID, cursor: request.cursor)
            guard let self, self.presentationID == session,
                  let state = self.state, self.window?.isVisible == true else { return }
            switch result {
            case .markdown(let markdown, let more, _):
                state.appendDetailChunk(
                    markdown, more: more,
                    generation: request.generation, document: request.document)
            case .failure, nil:
                state.failDetailMore(generation: request.generation, document: request.document)
            }
        }
    }

    private func pushPluginList(sourceKey: PluginRowSourceKey, listID: String, title: String) {
        let generation = state?.enterList(sourceKey: sourceKey, listID: listID, title: title)
        guard let generation else { return }
        resolveList(sourceKey: sourceKey, listID: listID, generation: generation, session: presentationID)
    }

    private func resolveList(
        sourceKey: PluginRowSourceKey,
        listID: String,
        generation: Int,
        session: UInt64
    ) {
        guard let source = CommandPaletteExtensions.shared.rowSource(for: sourceKey) else {
            state?.updateList(.failed(L(.commandPalettePluginRowError)), generation: generation)
            return
        }
        Task { @MainActor [weak self] in
            let result = await source.loadList(id: listID, query: "", cursor: nil)
            guard let self, self.presentationID == session,
                  let state = self.state, self.window?.isVisible == true else { return }
            switch result {
            case .rows(let rows, let more):
                state.updateList(.loaded(rows), more: more, generation: generation)
            case .failure(let message):
                state.updateList(.failed(message), generation: generation)
            case nil:
                state.updateList(.failed(L(.commandPalettePluginRowError)), generation: generation)
            }
        }
    }

    private func retryList() {
        guard let request = state?.retryList() else { return }
        resolveList(
            sourceKey: request.sourceKey, listID: request.listID,
            generation: request.generation, session: presentationID)
    }

    private func loadMoreList() {
        guard let state, let request = state.beginListMore() else { return }
        guard let source = CommandPaletteExtensions.shared.rowSource(for: request.sourceKey) else {
            state.failListMore(generation: request.generation)
            return
        }
        let session = presentationID
        Task { @MainActor [weak self] in
            let result = await source.loadList(
                id: request.listID, query: "", cursor: request.cursor)
            guard let self, self.presentationID == session,
                  let state = self.state, self.window?.isVisible == true else { return }
            switch result {
            case .rows(let rows, let more):
                state.appendListRows(rows, more: more, generation: request.generation)
            case .failure, nil:
                state.failListMore(generation: request.generation)
            }
        }
    }

    /// Recompute a visible palette's rows in place after an async plugin row
    /// source finishes loading — no popToRoot, so a drilled-in Detail survives.
    func refreshVisibleRows() {
        guard let state, window?.isVisible == true else { return }
        state.notePluginRowsChanged()
    }

    /// Run the pending confirmation's action, then dismiss. Reads `perform`
    /// before `close()` (which nils `state` via `windowWillClose`).
    private func confirmPending() {
        guard let perform = state?.pendingConfirmation?.perform else { return }
        close()
        Task { await perform() }
    }

    private func cancel() {
        close()
    }

    /// Force a currency-rates refresh from the footer button and confirm with a
    /// toast. The palette stays open (the toast panel can't become key), so an
    /// updated conversion row re-renders in place.
    private func refreshRates() {
        Task { @MainActor in
            let updated = await CurrencyRatesService.shared.forceRefresh()
            if updated, let date = CurrencyRatesService.shared.rateTable?.date {
                ToastPresenter.shared.show(.success(L(.toastRatesUpdated, date)))
            } else {
                ToastPresenter.shared.show(.failure(L(.toastRatesUpdateFailed)))
            }
        }
    }

    override func close() {
        guard !isClosing else { return }
        isClosing = true
        savePosition()
        resetPresentation()
        if restoresFocusOnClose { restoreFocusToPreviousApp() }
        previousApp = nil
        restoresFocusOnClose = true
        window?.orderOut(nil)
        if !hasResumablePage, let state {
            state.resetToRoot()
            applyPanelSize(nil)
            syncSearchFieldText("")
            if let searchField, searchField.isHidden {
                searchField.isHidden = false
            }
        }
        isClosing = false
    }

    private func restoreFocusToPreviousApp() {
        guard let previousApp, !previousApp.isTerminated else { return }
        _ = previousApp.activate(from: .current)
        let hasOtherWindows = NSApp.windows.contains {
            $0.isVisible && $0 !== window
        }
        if !hasOtherWindows { NSApp.hide(nil) }
    }

    private func resetPresentation() {
        guard isPresented else { return }
        isPresented = false
        presentationID &+= 1
        activePerf?.cancel()
        activePerf = nil
        if let state {
            state.customPageLevel?.page.onDisappear?()
            hasResumablePage = state.isResumablePage
            if state.isConfirming {
                state.cancelConfirmation()
            }
        }
        activationGate.cancel()
        removeKeyMonitor()
        if let window, window.firstResponder !== window {
            window.makeFirstResponder(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        resetPresentation()
    }

    func windowDidMove(_ notification: Notification) {
        savePosition()
    }

    /// Close when focus moves away (Spotlight UX). That click already chose the
    /// next app, so do not drag focus back to where the palette came from.
    func windowDidResignKey(_ notification: Notification) {
        restoresFocusOnClose = false
        close()
    }
}

enum CommandPalettePortKillToast {
    @MainActor
    static func style(for record: PortRecord, result: PortKillResult) -> ToastStyle {
        switch result {
        case .success:
            return .success(L(.toastPortKillSuccess, record.processName, String(record.port)))
        case .failure(.permissionDenied):
            return .failure(L(.toastPortKillPermissionDenied, record.processName))
        case .failure(.processGone):
            return .success(L(.toastPortKillGone, record.processName))
        case .failure(.other(let code)):
            return .failure(L(.toastPortKillFailed, record.processName, String(code)))
        }
    }
}
