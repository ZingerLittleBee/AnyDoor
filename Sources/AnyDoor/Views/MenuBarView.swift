import SwiftUI
import AppKit
import ClipboardHistory
import PluginInterface
import PluginSupport

/// Identifies which kind of hover-anchored popover should be mounted next.
///
/// Built-in `.submenu` cells (e.g. App Shortcuts, Port Manager) hover-show
/// their dedicated popover content. Built-in `.action` cells that produce
/// clipboard history (OCR / pick color / QR code / screenshot) hover-show
/// the unified `ClipboardHistoryPopoverView`. The `.history` case carries the
/// owning `BuiltinItem` (not the `ClipboardHistoryKind`) so the anchor frame is
/// keyed per cell: several builtins map to the same kind (e.g. screenshot /
/// captureWindow / captureFullscreen / captureTimer all use `.screenshot`), and
/// keying by kind let the last cell to report a frame clobber the others' anchor.
/// The popover content is still derived from `item.historyKind`.
private enum HoverPopoverTarget: Hashable {
    case submenu(BuiltinItem)
    case history(BuiltinItem)

    init?(_ item: BuiltinItem) {
        if item.kind == .submenu {
            self = .submenu(item)
        } else if item.historyKind != nil {
            self = .history(item)
        } else {
            return nil
        }
    }
}

struct MenuBarView: View {
    /// Invoked when a cell action needs the controller to dismiss the panel
    /// (e.g. before opening another window).
    let onRequestClose: () -> Void
    /// Whether the panel showing this view is still up. Esc, a click
    /// elsewhere, or a newer panel ends it; the popover hiding on hover-out
    /// does not.
    var isPanelCurrent: @MainActor () -> Bool = { false }
    /// Closes the panel showing this view and returns true, or does nothing
    /// and returns false once that panel is gone, so a slow clipboard copy
    /// can never close a newer panel.
    var closePanelIfCurrent: @MainActor () -> Bool = { false }
    /// Where a history popover's paste goes once the panel closes. The click
    /// that opened the panel can activate another display's frontmost app,
    /// so the controller resolves the app the user was working in.
    var pasteTarget: @MainActor () -> ClipboardHistoryPasteTarget = {
        .frontmost
    }
    var clipboardHistoryModule: ClipboardHistoryModule? = nil
    /// Snapshot at panel opening: its AppKit host measures content only once.
    var isSecureInputEnabled = false
    var secureInputHolder: SecureInputHolder? = nil

    @State private var panel = PanelStore.shared
    @State private var cpuStore = CPUControlStore.shared
    @State private var updateService = UpdateService.shared
    @State private var popover: HoverPopover?
    @State private var gate = HoverGate()
    // One trigger frame per hover target so hover-anchored popovers can be
    // mounted from any `.submenu`-kind cell or any `.action`-kind cell that
    // owns a clipboard history bucket.
    @State private var triggerFrames: [HoverPopoverTarget: NSRect] = [:]
    @State private var panelFrame: NSRect = .zero
    // The target whose popover should be mounted on the next `gate.onShow`.
    @State private var activeHoverTarget: HoverPopoverTarget? = nil
    // The target whose content is currently mounted in the popover. Lets a
    // re-fire for the same cell re-anchor instead of rebuilding the SwiftUI tree.
    @State private var mountedTarget: HoverPopoverTarget? = nil

    static let width: CGFloat = 384

    var body: some View {
        let layout = PanelLayout(entries: panel.topLevelEntries)
        VStack(alignment: .leading, spacing: 10) {
            if isSecureInputEnabled {
                SecureInputWarningView(holder: secureInputHolder ?? .unknown)
                    .padding(.horizontal, 6)
            }

            if let version = updateService.availableVersion {
                UpdateBannerView(
                    version: version,
                    onActivate: {
                        updateService.checkForUpdates()
                    },
                    onDismiss: {
                        updateService.dismissBannerForThisSession()
                    }
                )
            }

            toggleCards(layout)

            if !layout.entries(in: .brightness).isEmpty {
                PanelBrightnessCard()
            }

            let desktop = layout.entries(in: .desktop)
            if !desktop.isEmpty {
                toggleGrid(desktop, columns: 4)
                    .padding(5)
                    .panelCard()
            }

            ForEach(layout.commandRows, id: \.first?.id) { blocks in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(blocks) { commandBlock($0) }
                }
            }
        }
        .padding(12)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(ScreenFrameReader { panelFrame = $0 })
        .task {
            await panel.refreshAll()
        }
        .onAppear {
            _ = ensurePopover()
            wireGate()
        }
        .onDisappear {
            releasePopover()
        }
        .focusEffectDisabled()
    }

    @ViewBuilder
    private func toggleCards(_ layout: PanelLayout) -> some View {
        let session = layout.entries(in: .session)
        let quick = layout.entries(in: .quickToggles)
        if !session.isEmpty || !quick.isEmpty {
            HStack(spacing: 10) {
                if !session.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(session) { sessionRow($0) }
                    }
                    .padding(5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .panelCard()
                }
                if !quick.isEmpty {
                    toggleGrid(quick, columns: session.isEmpty ? 4 : 2)
                        .padding(5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .panelCard()
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func sessionRow(_ entry: PanelEntry) -> some View {
        switch entry.source {
        case .builtin(.keepAwake):
            PanelSessionRow(entry: entry, action: { activate(entry) }) { keepAwakeDurationMenu }
        case .builtin(.scheduledShutdown):
            PanelSessionRow(entry: entry, action: { activate(entry) }) { scheduledShutdownDurationMenu }
        default:
            PanelSessionRow(entry: entry, action: { activate(entry) }) { EmptyView() }
        }
    }

    private func toggleGrid(_ entries: [PanelEntry], columns: Int) -> some View {
        PanelGrid(items: entries, columns: columns) { entry in
            PanelToggleTile(entry: entry) { activate(entry) }
        }
    }

    private func commandBlock(_ block: PanelLayout.Block) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let titleKey = block.section.titleKey {
                LocalizedText(titleKey)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .accessibilityAddTraits(.isHeader)
            }
            PanelGrid(items: block.entries, columns: block.columns) { commandCell($0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func commandCell(_ entry: PanelEntry) -> some View {
        if case let .builtin(item) = entry.source {
            if let target = HoverPopoverTarget(item) {
                PanelActionCell(
                    entry: entry,
                    isPopoverShown: mountedTarget == target,
                    badge: badge(for: item)
                ) {
                    activate(entry)
                }
                .background(ScreenFrameReader { triggerFrames[target] = $0 })
                .onHoverSafe { triggerHover($0, target: target) }
            } else {
                PanelActionCell(entry: entry) { activate(entry) }
            }
        }
    }

    private func badge(for item: BuiltinItem) -> AnyView? {
        guard item.kind == .submenu else { return nil }
        if item == .cpuControl { return cpuControlBadge() }
        return PluginRegistry.shared.panelRowBadge(for: item).map { AnyView(panelBadgeView($0)) }
    }

    private func activate(_ entry: PanelEntry) {
        guard case let .builtin(item) = entry.source else { return }
        guard entry.permission != .denied else {
            openPermissionsSettings()
            return
        }
        switch entry.kind {
        case .toggle: Task { await panel.toggle(item) }
        case .action: Task { await panel.run(item) }
        case .submenu: triggerSubmenu(item)
        case .brightnessControl, .hiddenHotkey: break
        }
    }

    /// SwiftUI Menu rendered inside the Keep Awake row's trailing accessory.
    /// Exposes the duration presets without expanding the popover system —
    /// scoped to this single row by design (see `mountPopoverContent` warning).
    @ViewBuilder
    private var keepAwakeDurationMenu: some View {
        let state = panel.keepAwakeState
        Menu {
            Button {
                Task { await panel.setKeepAwakeDuration(.indefinite) }
            } label: {
                // Prefix marker is simpler than wrestling SwiftUI Menu into
                // showing a real check glyph; the chosen item still reads
                // clearly in both languages.
                Text(durationMenuLabel(.keepAwakeDurationIndefinite, checked: state == .indefinite))
            }
            Divider()
            ForEach(KeepAwakePreset.timed, id: \.minutes) { preset in
                keepAwakeDurationButton(preset.duration, titleKey: preset.titleKey)
            }
            if state.isOn {
                Divider()
                Button(role: .destructive) {
                    Task { await panel.setKeepAwakeDuration(nil) }
                } label: {
                    LocalizedText(.keepAwakeDurationTurnOff)
                }
            }
        } label: {
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L(.keepAwakeDurationMenuHelp))
    }

    @ViewBuilder
    private func keepAwakeDurationButton(_ duration: KeepAwakeDuration, titleKey: L10n.Key) -> some View {
        Button {
            Task { await panel.setKeepAwakeDuration(duration) }
        } label: {
            // Timed durations never get a check mark — the row's subtitle
            // already shows the active end-time which is the more useful cue.
            Text(L(titleKey))
        }
    }

    /// SwiftUI Menu rendered inside the Scheduled Shutdown row's trailing
    /// accessory. Mirrors `keepAwakeDurationMenu`: countdown presets without
    /// expanding the popover system.
    @ViewBuilder
    private var scheduledShutdownDurationMenu: some View {
        let state = panel.scheduledShutdownState
        Menu {
            scheduledShutdownDurationButton(15, titleKey: .scheduledShutdownDuration15Min)
            scheduledShutdownDurationButton(30, titleKey: .scheduledShutdownDuration30Min)
            scheduledShutdownDurationButton(60, titleKey: .scheduledShutdownDuration1Hour)
            scheduledShutdownDurationButton(120, titleKey: .scheduledShutdownDuration2Hour)
            if state.isArmed {
                Divider()
                Button(role: .destructive) {
                    Task { await panel.setScheduledShutdownDuration(nil) }
                } label: {
                    LocalizedText(.scheduledShutdownDurationCancel)
                }
            }
        } label: {
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L(.scheduledShutdownDurationMenuHelp))
    }

    @ViewBuilder
    private func scheduledShutdownDurationButton(_ minutes: Int, titleKey: L10n.Key) -> some View {
        Button {
            Task { await panel.setScheduledShutdownDuration(.minutes(minutes)) }
        } label: {
            Text(L(titleKey))
        }
    }

    private func durationMenuLabel(_ key: L10n.Key, checked: Bool) -> String {
        let title = L(key)
        return checked ? "✓ " + title : title
    }

    private func cpuControlBadge() -> AnyView? {
        let throttledGroups = cpuStore.activeThrottledGroupCount
        if throttledGroups > 0 {
            return AnyView(
                HStack(spacing: 2) {
                    Image(systemName: "leaf.fill")
                        .font(.system(size: 8, weight: .bold))
                    Text("\(throttledGroups)")
                        .font(.system(size: 9.5, weight: .semibold))
                        .monospacedDigit()
                }
                .foregroundStyle(.teal)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Capsule(style: .continuous).fill(Color.teal.opacity(0.16)))
                .fixedSize()
            )
        }
        if cpuStore.autoYieldEnabled {
            let color: Color = cpuStore.isPausedForUserIdle ? .orange : .green
            let symbol = cpuStore.isPausedForUserIdle ? "moon.zzz.fill" : "shield.lefthalf.filled"
            let labelKey: L10n.Key = cpuStore.isPausedForUserIdle ? .cpuMenuBadgeIdle : .cpuMenuBadgeAuto
            return AnyView(
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2.5)
                    .background(Capsule(style: .continuous).fill(color.opacity(0.16)))
                    .fixedSize()
                    .help(L(labelKey))
            )
        }
        return nil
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

    private func wireGate() {
        gate.onShow = {
            guard let target = activeHoverTarget else { return }
            // `mountPopoverContent` owns the `popover.show` call so submenu (sync)
            // and history (async after store reload) paths stay symmetric.
            mountPopoverContent(for: target)
        }
        gate.onHide = {
            CPUControlStore.shared.stopMonitoring(consumer: "popover")
            popover?.scheduleHide()
            popover?.needsKeyFocus = false
            mountedTarget = nil
        }
    }

    /// Drive `HoverGate` from a cell's `onHover` while keeping `activeHoverTarget`
    /// in sync. `activeHoverTarget` MUST be updated before calling
    /// `gate.triggerHover(true)`: when the gate is already shown,
    /// `HoverGate.scheduleShow` schedules a coalesced `onShow` that reads
    /// `activeHoverTarget` (the latest crossed cell) to decide what to mount.
    /// `scheduleShow` also cancels the pending hide queued by the previous cell's
    /// leave event synchronously, so the popover stays open across the crossing.
    private func triggerHover(_ hovered: Bool, target: HoverPopoverTarget) {
        if hovered {
            activeHoverTarget = target
            gate.triggerHover(true)
        } else {
            guard activeHoverTarget == target else { return }
            gate.triggerHover(false)
        }
    }

    /// Mount the SwiftUI content appropriate for `target` and toggle the
    /// popover's `needsKeyFocus` flag for views that need first-responder.
    ///
    /// Sole owner of `popover.show(anchoredTo:)` for hover-anchored content:
    /// submenu cases anchor at the end of their branch via `anchorPopover`;
    /// `.history` and refresh-bearing plugin popovers defer inside a `Task`
    /// so the popover only appears (or re-measures) after their store work
    /// completes. Invoked from `wireGate`'s
    /// `onShow` — once after the 400ms first-show delay, and again (after
    /// `HoverGate.refreshDelay`) when the gate is already shown and the user
    /// rests on a new hover target.
    private func mountPopoverContent(for target: HoverPopoverTarget) {
        let popover = ensurePopover()
        // Re-fire for the cell already mounted (coalesced crossing back onto the
        // same cell): the popover views observe their own stores and update in
        // place, so just re-anchor instead of rebuilding the SwiftUI tree.
        if target == mountedTarget {
            if target == .submenu(.cpuControl) {
                CPUControlStore.shared.startMonitoring(consumer: "popover")
            }
            if let frame = convertedTriggerFrame(for: target) {
                popover.show(anchoredTo: frame)
            }
            return
        }
        if mountedTarget == .submenu(.cpuControl) {
            CPUControlStore.shared.stopMonitoring(consumer: "popover")
        }
        switch target {
        case .submenu(.appShortcuts):
            popover.needsKeyFocus = false
            popover.updateContent {
                AppShortcutsPopoverView(
                    entries: panel.appShortcutChildren,
                    onHoverChange: { gate.popoverHover($0) },
                    onSelect: { entry in
                        if case let .appShortcut(id) = entry.source,
                           let binding = panel.binding(id: id) {
                            AppSwitcher.toggle(
                                bundleID: binding.appBundleID,
                                appPath: binding.appPath
                            )
                        }
                    },
                    appPath: { entry in
                        guard case let .appShortcut(id) = entry.source,
                              let binding = panel.binding(id: id) else { return nil }
                        return binding.appPath
                    }
                )
            }
            anchorPopover(popover, to: target)
        case .submenu(.portManager):
            popover.needsKeyFocus = true
            popover.updateContent {
                PortManagerPopoverView(
                    inventory: PortInventory.shared,
                    onHoverChange: { gate.popoverHover($0) },
                    onClose: {
                        PortInventory.shared.searchText = ""
                        gate.reset()
                        popover.hide()
                    }
                )
            }
            Task { await PortInventory.shared.refresh() }
            anchorPopover(popover, to: target)
        case .submenu(.cpuControl):
            popover.needsKeyFocus = true
            popover.updateContent {
                CPUManagerPopoverView(
                    store: CPUControlStore.shared,
                    presentation: .popover,
                    onOpenWindow: {
                        openCPUMonitorWindow()
                    },
                    onHoverChange: { gate.popoverHover($0) },
                    onClose: {
                        CPUControlStore.shared.stopMonitoring(consumer: "popover")
                        gate.reset()
                        popover.hide()
                    }
                )
            }
            CPUControlStore.shared.startMonitoring(consumer: "popover")
            anchorPopover(popover, to: target)
        case .submenu(.windowLayout):
            popover.needsKeyFocus = false
            popover.updateContent {
                WindowLayoutPopoverView(
                    entries: panel.windowLayoutChildren,
                    onHoverChange: { gate.popoverHover($0) },
                    onSelect: { item in
                        Task { await panel.run(item) }
                        gate.reset()
                        popover.hide()
                        onRequestClose()
                    }
                )
            }
            anchorPopover(popover, to: target)
        case .submenu(.bluetoothBattery):
            popover.needsKeyFocus = false
            popover.updateContent {
                BluetoothBatteryPopoverView(
                    service: BluetoothBatteryService.shared,
                    onHoverChange: { gate.popoverHover($0) }
                )
            }
            Task { await BluetoothBatteryService.shared.refresh() }
            anchorPopover(popover, to: target)
        case .submenu(let item):
            // Any other submenu command belongs to an installed Native Plugin
            // (Core cells all have named branches above); mount its contributed
            // popover generically so Core control flow never names a plugin.
            guard let spec = PluginRegistry.shared.panelPopover(for: item) else { break }
            popover.needsKeyFocus = spec.needsKeyFocus
            let context = PluginPanelPopoverContext(
                onHoverChange: { gate.popoverHover($0) },
                dismissPopover: {
                    gate.reset()
                    popover.hide()
                },
                closePanel: { onRequestClose() }
            )
            func mountPluginContent() {
                popover.updateContent { spec.makeContent(context) }
            }
            mountPluginContent()
            anchorPopover(popover, to: target)
            if let refresh = spec.refresh {
                // Refresh off the hover tick, then remount and re-anchor so the
                // popover resizes to the fresh data (mirrors the hosts flow).
                Task { @MainActor in
                    await refresh()
                    guard mountedTarget == target else { return }
                    mountPluginContent()
                    if let frame = convertedTriggerFrame(for: target) {
                        popover.show(anchoredTo: frame)
                    }
                }
            }
        case .history(let item):
            // Content is keyed by the kind (several items share `.screenshot`);
            // the anchor is keyed by the item so each cell anchors to itself.
            guard let kind = item.historyKind else { break }
            guard let clipboardHistoryModule else { break }
            // The popover shows no total, sources or tags, so its first page
            // skips the history-wide scans behind them.
            let presentation = ClipboardHistoryPresentationModel(
                module: clipboardHistoryModule,
                loadsAggregates: false
            )
            popover.needsKeyFocus = true
            popover.updateContent {
                ClipboardHistoryPopoverView(
                    presentation: presentation,
                    facet: kind.contentFacet,
                    titleKey: kind.titleKey,
                    onHoverChange: { gate.popoverHover($0) },
                    onDismissPopover: {
                        gate.reset()
                        popover.hide()
                    },
                    panel: ClipboardHistoryCommitSurface(
                        isOpen: isPanelCurrent,
                        close: { then in
                            // A commit that outlived its panel leaves the
                            // newer one alone, and this view's state too.
                            guard isPanelCurrent() else { return }
                            gate.reset()
                            popover.hide()
                            guard closePanelIfCurrent() else { return }
                            // Both panels ordered out synchronously and never
                            // activated AnyDoor. `pasteTarget` brings back the
                            // app the user was in when the opening click
                            // activated another one.
                            then()
                        },
                        pasteTarget: pasteTarget
                    )
                )
            }
            anchorPopover(popover, to: .history(item))
        }
    }

    /// Anchor `popover` to `target`'s cached cell frame and record what is now
    /// mounted. A missing frame is a no-op: never fall back to anchoring the
    /// popover against the whole panel, which mispositions it (see #P1).
    private func anchorPopover(_ popover: HoverPopover, to target: HoverPopoverTarget) {
        mountedTarget = target
        guard let frame = convertedTriggerFrame(for: target) else { return }
        popover.show(anchoredTo: frame)
    }

    private func ensurePopover() -> HoverPopover {
        if let popover { return popover }
        let created = HoverPopover { EmptyView() }
        popover = created
        return created
    }

    /// The panel hosting this view is being torn down
    /// (`MenuBarController.hidePanel` has already ordered every hover panel
    /// out). The gate's callbacks and the mounted popover content capture this
    /// view's state, which owns the gate and the popover, so release them here;
    /// otherwise every showing of the panel leaks a `HoverPopover` and its
    /// window. `onAppear` creates and wires fresh ones.
    private func releasePopover() {
        CPUControlStore.shared.stopMonitoring(consumer: "popover")
        gate.onShow = {}
        gate.onHide = {}
        gate.reset()
        popover?.tearDown()
        popover = nil
        activeHoverTarget = nil
        mountedTarget = nil
    }

    private func convertedTriggerFrame(for target: HoverPopoverTarget) -> NSRect? {
        guard let cell = triggerFrames[target], !panelFrame.isEmpty else { return nil }
        return NSRect(x: panelFrame.minX, y: cell.minY, width: panelFrame.width, height: cell.height)
    }

    private func triggerSubmenu(_ item: BuiltinItem) {
        if item == .cpuControl {
            openCPUMonitorWindow()
            return
        }
        activeHoverTarget = .submenu(item)
        gate.showImmediately()
    }

    private func openCPUMonitorWindow() {
        CPUMonitorWindowController.shared.show()
        gate.reset()
        popover?.hide()
        CPUControlStore.shared.stopMonitoring(consumer: "popover")
        onRequestClose()
    }

    private func openPermissionsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct ScreenFrameReader: NSViewRepresentable {
    var onChange: (NSRect) -> Void

    func makeNSView(context: Context) -> FrameReportingView {
        let view = FrameReportingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: FrameReportingView, context: Context) {
        nsView.onChange = onChange
    }

    final class FrameReportingView: NSView {
        var onChange: ((NSRect) -> Void)?
        private var lastFrame: NSRect = .zero
        private var scrollObserver: NSObjectProtocol?

        nonisolated override func viewDidMoveToWindow() {
            MainThreadIsolation.run {
                super.viewDidMoveToWindow()
                // Fires on both attach and detach; on detach `enclosingScrollView`
                // is nil, so this also tears the observer down (no deinit needed,
                // which Swift 6 forbids for this non-Sendable token anyway).
                observeEnclosingScroll()
                reportFrame()
            }
        }

        /// When the panel content scrolls (tall feature lists), the cell's
        /// on-screen position changes without triggering a layout pass, so the
        /// cached hover-popover anchor would go stale. Track the enclosing
        /// scroll view's clip bounds and re-report on every scroll.
        private func observeEnclosingScroll() {
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
                self.scrollObserver = nil
            }
            guard let clipView = enclosingScrollView?.contentView else { return }
            clipView.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainThreadIsolation.run { self?.reportFrame() }
            }
        }

        nonisolated override func setFrameSize(_ newSize: NSSize) {
            MainThreadIsolation.run {
                super.setFrameSize(newSize)
                reportFrame()
            }
        }

        nonisolated override func setFrameOrigin(_ newOrigin: NSPoint) {
            MainThreadIsolation.run {
                super.setFrameOrigin(newOrigin)
                reportFrame()
            }
        }

        nonisolated override func layout() {
            MainThreadIsolation.run {
                super.layout()
                reportFrame()
            }
        }

        private func reportFrame() {
            guard let window else { return }
            let frame = window.convertToScreen(convert(bounds, to: nil))
            guard frame != lastFrame else { return }
            lastFrame = frame
            onChange?(frame)
        }
    }
}

private struct PanelGrid<Item: Identifiable, Cell: View>: View {
    let items: [Item]
    let columns: Int
    @ViewBuilder let cell: (Item) -> Cell

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(stride(from: 0, to: items.count, by: columns)), id: \.self) { start in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(items[start..<min(start + columns, items.count)]) { item in
                        cell(item).frame(maxWidth: .infinity)
                    }
                    ForEach(0..<max(0, start + columns - items.count), id: \.self) { _ in
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
