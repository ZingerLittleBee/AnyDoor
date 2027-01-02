import SwiftData
import SwiftUI
import OSLog
import PluginInterface

private let logger = Logger(subsystem: "dev.bybee.AnyDoor", category: "panel")

/// Single source of truth for the merged panel data.
///
/// Owns the provider registry, reads BuiltinPreference / KeyBinding from SwiftData,
/// and exposes three collections to the views:
/// - `topLevelEntries` — built-in items, sorted by displayOrder
/// - `appShortcutChildren` — KeyBinding rows, sorted by KeyBinding.displayOrder
/// - `windowLayoutChildren` — the four window-layout action children, sorted by displayOrder
@Observable @MainActor
final class PanelStore {
    static let shared = PanelStore()

    private(set) var topLevelEntries: [PanelEntry] = []
    private(set) var appShortcutChildren: [PanelEntry] = []
    private(set) var windowLayoutChildren: [PanelEntry] = []
    private(set) var brightnessHotkeyEntries: [PanelEntry] = []
    private(set) var appShortcutPaths: [UUID: String] = [:]
    private(set) var appShortcutBundleIDs: [UUID: String] = [:]
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var cachedAppShortcutRecords: [AppShortcutRecord] = []

    /// The window-layout child items that are partitioned out of topLevelEntries
    /// and exposed separately via `windowLayoutChildren`.
    static let windowLayoutChildKeys: Set<BuiltinItem> = [
        .windowLeftHalf, .windowRightHalf, .windowMaximize, .windowCenter,
        .windowTopHalf, .windowBottomHalf,
        .windowTopLeftQuarter, .windowTopRightQuarter,
        .windowBottomLeftQuarter, .windowBottomRightQuarter,
        .windowLeftThird, .windowCenterThird, .windowRightThird,
        .windowLeftTwoThirds, .windowRightTwoThirds,
        .windowMoveNextDisplay, .windowMovePreviousDisplay,
    ]

    private var providers: [BuiltinItem: any BuiltinProvider] = [:]
    private var modelContainer: ModelContainer?

    /// Recompiles hotkey snapshots after a mutation changes a hotkey source.
    /// PluginRegistry wires this to its paired HotkeyCoordinator at bootstrap.
    private var refreshHotkeys: @MainActor () -> Void = {}

    /// Whether a built-in command currently exists for the user. Wired to
    /// `PluginRegistry.isAvailable` in the app: commands claimed by an
    /// uninstalled Native Plugin are dropped from every rebuilt collection,
    /// so no panel row, palette entry, or settings row surfaces them.
    private var commandAvailability: @MainActor (BuiltinItem) -> Bool = { _ in true }

    /// Cached toggle states by item key. Refreshed on `refreshAll()`.
    private var toggleStates: [BuiltinItem: Bool] = [:]

    /// Cached permission states by item key.
    private var permissionStates: [BuiltinItem: PermissionStatus] = [:]

    /// Current Keep Awake state. Owns the `.timed(endDate:)` value used by the
    /// subtitle so views don't have to poll the provider on every rebuild.
    /// Pushed in via `onKeepAwakeStateChange` from the provider's expiration
    /// callback and from explicit mutations through `setKeepAwakeDuration`.
    private(set) var keepAwakeState: KeepAwakeState = .off

    /// Current Scheduled Shutdown state. Owns the `.armed(fireDate:)` value used
    /// by the subtitle. Pushed in via `onScheduledShutdownStateChange` on every
    /// service transition, including the ones `toggle` and
    /// `setScheduledShutdownDuration` make (the service pushes synchronously),
    /// and re-read by `refreshAll()`.
    private(set) var scheduledShutdownState: ScheduledShutdownState = .off

    /// Per-item in-flight guard preventing overlapping toggles from desynchronizing state.
    private var togglesInFlight: Set<BuiltinItem> = []

    /// Per-item in-flight guard preventing overlapping action runs from racing.
    private var actionsInFlight: Set<BuiltinItem> = []

    /// Handle for the language-change observation loop. Stored so re-bootstrap
    /// (used by tests) cancels the previous loop instead of stacking another.
    private var languageObservationTask: Task<Void, Never>?

    /// The service behind the Scheduled Shutdown row. `bootstrap` subscribes
    /// this store to its `onChange`. Injected so tests drive a service with a
    /// mock executor and warning instead of the shared one.
    private let scheduledShutdown: ScheduledShutdownService

    /// Shows the notice for a command whose provider threw. Injected so tests
    /// record notices instead of opening the toast window.
    private let presentToast: @MainActor (ToastStyle) -> Void

    private let defaults: UserDefaults

    init(
        scheduledShutdown: ScheduledShutdownService = .shared,
        defaults: UserDefaults = .standard,
        presentToast: @escaping @MainActor (ToastStyle) -> Void = { ToastPresenter.shared.show($0) }
    ) {
        self.scheduledShutdown = scheduledShutdown
        self.defaults = defaults
        self.presentToast = presentToast
    }

    func bootstrap(
        modelContainer: ModelContainer,
        providers: [any BuiltinProvider],
        commandAvailability: @escaping @MainActor (BuiltinItem) -> Bool = { _ in true },
        refreshHotkeys: @escaping @MainActor () -> Void = {}
    ) {
        self.modelContainer = modelContainer
        self.commandAvailability = commandAvailability
        self.refreshHotkeys = refreshHotkeys
        self.providers = [:]
        for provider in providers {
            self.providers[provider.itemKey] = provider
        }
        // The only path that carries the service's transitions into the
        // Scheduled Shutdown cache (`refreshAll` also re-reads its state when
        // the panel or palette opens). The service pushes every transition
        // synchronously, and launch bootstraps this store (through
        // `PluginRegistry.bootstrap`) before the service's `bootstrapOnLaunch`,
        // so a restored schedule reaches the row too.
        scheduledShutdown.onChange = { [weak self] state in
            self?.onScheduledShutdownStateChange(state)
        }
        rebuild()
        observeLanguageChanges()
    }

    /// Register an installed plugin's providers (PluginRegistry install hook).
    /// The caller triggers the rebuild via the refresh hook.
    func registerProviders(_ newProviders: [any BuiltinProvider]) {
        for provider in newProviders {
            providers[provider.itemKey] = provider
        }
    }

    /// Drop the providers of an uninstalled plugin's claimed commands
    /// (PluginRegistry uninstall hook).
    func unregisterProviders(for items: Set<BuiltinItem>) {
        for item in items {
            providers[item] = nil
            toggleStates[item] = nil
            permissionStates[item] = nil
        }
    }

    /// Recompute `topLevelEntries`, `appShortcutChildren`, `windowLayoutChildren`,
    /// and `brightnessHotkeyEntries` from SwiftData + cached states.
    func rebuild() {
        guard let container = modelContainer else { return }
        let context = container.mainContext

        // Built-in preferences → topLevelEntries (and windowLayoutChildren)
        var topLevel: [PanelEntry] = []
        var windowChildren: [PanelEntry] = []
        var brightnessHotkeys: [PanelEntry] = []
        if let prefs = try? context.fetch(
            FetchDescriptor<BuiltinPreference>(sortBy: [SortDescriptor(\.displayOrder)])
        ) {
            for pref in prefs {
                guard let item = BuiltinItem(rawValue: pref.itemKey) else { continue }
                // Uninstalled-plugin commands are invisible everywhere; their
                // preference row is retained so a reinstall restores it.
                guard commandAvailability(item) else { continue }
                let hotkey = pref.keyCode.flatMap { code in
                    pref.modifierFlags.map { mods in
                        HotkeyDescriptor(keyCode: code, modifierFlags: mods)
                    }
                }
                let isWindowChild = Self.windowLayoutChildKeys.contains(item)
                let entry = PanelEntry(
                    id: PanelEntry.id(for: .builtin(item)),
                    source: .builtin(item),
                    displayOrder: pref.displayOrder,
                    isVisible: isWindowChild ? true : pref.isVisible,
                    hotkey: hotkey,
                    title: "",
                    subtitle: subtitle(for: item),
                    wordStartAliases: item.paletteAliases,
                    symbol: item.symbol,
                    kind: item.kind,
                    toggleState: item.kind == .toggle ? toggleStates[item] : nil,
                    permission: permissionStates[item] ?? .notRequired
                )
                if item.kind == .hiddenHotkey {
                    brightnessHotkeys.append(entry)
                } else if isWindowChild {
                    windowChildren.append(entry)
                } else {
                    topLevel.append(entry)
                }
            }
        }

        var children: [PanelEntry] = []
        var pathMap: [UUID: String] = [:]
        var bundleIDMap: [UUID: String] = [:]
        var shortcutRecords: [AppShortcutRecord] = []
        if let bindings = try? context.fetch(
            FetchDescriptor<KeyBinding>(sortBy: [SortDescriptor(\.displayOrder)])
        ) {
            shortcutRecords.reserveCapacity(bindings.count)
            for binding in bindings {
                pathMap[binding.id] = binding.appPath
                bundleIDMap[binding.id] = binding.appBundleID
                shortcutRecords.append(
                    AppShortcutRecord(id: binding.id, bundleID: binding.appBundleID, path: binding.appPath)
                )
                let descriptor: HotkeyDescriptor? = binding.keyCode >= 0
                    ? HotkeyDescriptor(keyCode: binding.keyCode,
                                       modifierFlags: binding.modifierFlags)
                    : nil
                let entry = PanelEntry(
                    id: PanelEntry.id(for: .appShortcut(binding.id)),
                    source: .appShortcut(binding.id),
                    displayOrder: binding.displayOrder,
                    isVisible: binding.isVisible,
                    hotkey: descriptor,
                    title: binding.appName,
                    subtitle: nil,
                    symbol: "app.fill",
                    kind: .submenu,
                    toggleState: nil,
                    permission: .notRequired
                )
                children.append(entry)
            }
        }

        self.topLevelEntries = topLevel.sorted { $0.displayOrder < $1.displayOrder }
        self.appShortcutChildren = children
        self.appShortcutPaths = pathMap
        self.appShortcutBundleIDs = bundleIDMap
        self.cachedAppShortcutRecords = shortcutRecords
        self.windowLayoutChildren = windowChildren.sorted { $0.displayOrder < $1.displayOrder }
        self.brightnessHotkeyEntries = brightnessHotkeys.sorted { $0.displayOrder < $1.displayOrder }
        self.revision &+= 1
    }

    private func subtitle(for item: BuiltinItem) -> String? {
        switch item {
        case .appShortcuts:
            let visible = appShortcutChildren.filter(\.isVisible).count
            return L(.portBindCount, visible)
        case .keepAwake:
            switch keepAwakeState {
            case .off:
                return nil
            case .indefinite:
                return L(.panelSubtitleKeepAwakeIndefinite)
            case .timed(let endDate):
                return Self.keepAwakeUntilSubtitle(
                    endDate: endDate,
                    now: Date(),
                    calendar: .current,
                    time: keepAwakeEndTimeString(endDate)
                )
            }
        case .scheduledShutdown:
            switch scheduledShutdownState {
            case .off:
                return nil
            case .armed(let fireDate):
                return L(.panelSubtitleShutdownAt, shutdownTimeString(fireDate))
            }
        default:
            return nil
        }
    }

    /// "Awake until <time>", naming the next day when the end time falls
    /// after midnight (an 8 or 12 hour preset started in the evening). Presets
    /// stay under 24 hours, so a different day is always tomorrow. The panel
    /// and palette rebuild this on open, so the hint follows the clock.
    static func keepAwakeUntilSubtitle(
        endDate: Date,
        now: Date,
        calendar: Calendar,
        time: String
    ) -> String {
        calendar.isDate(endDate, inSameDayAs: now)
            ? L(.panelSubtitleKeepAwakeUntil, time)
            : L(.panelSubtitleKeepAwakeUntilTomorrow, time)
    }

    /// Renders an end-time using the app's currently selected language.
    /// Built per call rather than cached statically because a `DateFormatter`'s
    /// locale is frozen at construction — switching language at runtime would
    /// otherwise leave the time stuck in the boot-time locale even though the
    /// surrounding strings update via `observeLanguageChanges`.
    private func keepAwakeEndTimeString(_ endDate: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        formatter.locale = LocalizationManager.shared.effectiveLocale
        return formatter.string(from: endDate)
    }

    /// Renders the shutdown target time using the app's current language. Built
    /// per call because a `DateFormatter`'s locale is frozen at construction.
    private func shutdownTimeString(_ fireDate: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        formatter.locale = LocalizationManager.shared.effectiveLocale
        return formatter.string(from: fireDate)
    }

    /// Toggles whose full state `refreshAll` takes from their owners after the
    /// provider loop (Keep Awake's `currentState`, the Scheduled Shutdown
    /// service), so it skips their boolean `readState`.
    private static let ownerStateToggles: Set<BuiltinItem> = [.keepAwake, .scheduledShutdown]

    func refreshToggles() async {
        await refreshProviders(includePermissions: false)
    }

    func refreshAll() async {
        await refreshProviders(includePermissions: true)
    }

    private func refreshProviders(includePermissions: Bool) async {
        let providerEntries = Array(providers)
        let keepAwakeProvider = providers[.keepAwake] as? KeepAwakeProvider

        let results = await withTaskGroup(
            of: (BuiltinItem, Bool?, PermissionStatus?).self,
            returning: [(BuiltinItem, Bool?, PermissionStatus?)].self
        ) { group in
            for (item, provider) in providerEntries {
                let shouldReadToggle = !Self.ownerStateToggles.contains(item) && (provider is any ToggleProvider)
                guard shouldReadToggle || includePermissions else { continue }
                group.addTask {
                    let toggleState: Bool?
                    if shouldReadToggle, let toggle = provider as? any ToggleProvider {
                        toggleState = try? await toggle.readState()
                    } else {
                        toggleState = nil
                    }
                    let permission: PermissionStatus? = includePermissions ? await provider.permission : nil
                    return (item, toggleState, permission)
                }
            }
            var collected: [(BuiltinItem, Bool?, PermissionStatus?)] = []
            collected.reserveCapacity(providerEntries.count)
            for await entry in group {
                collected.append(entry)
            }
            return collected
        }

        var changed = false
        for (item, toggleState, permission) in results {
            guard providers[item] != nil else { continue }
            if let toggleState, toggleStates[item] != toggleState {
                toggleStates[item] = toggleState
                changed = true
            }
            if let permission {
                let previous = permissionStates[item] ?? .notRequired
                permissionStates[item] = permission
                if previous != permission {
                    changed = true
                }
            }
        }

        if let keepAwakeProvider {
            let latestKeepAwake = await keepAwakeProvider.currentState
            if keepAwakeState != latestKeepAwake {
                keepAwakeState = latestKeepAwake
                changed = true
            }
            if toggleStates[.keepAwake] != latestKeepAwake.isOn {
                toggleStates[.keepAwake] = latestKeepAwake.isOn
                changed = true
            }
            if case .timed = latestKeepAwake {
                let currentSubtitle = topLevelEntries.first { $0.source == .builtin(.keepAwake) }?.subtitle
                if currentSubtitle != subtitle(for: .keepAwake) {
                    changed = true
                }
            }
        }

        let latestShutdown = scheduledShutdown.state
        if scheduledShutdownState != latestShutdown {
            scheduledShutdownState = latestShutdown
            changed = true
        }
        if toggleStates[.scheduledShutdown] != latestShutdown.isArmed {
            toggleStates[.scheduledShutdown] = latestShutdown.isArmed
            changed = true
        }

        if changed {
            rebuild()
        }
    }

    /// Toggle a built-in. Reads current state and flips it. A provider error is
    /// logged and shown once as a failure notice (`reportFailure`).
    ///
    /// Guarded against overlapping calls: a second invocation while the first is mid-flight
    /// is dropped, preventing two reads from observing the same stale state and double-flipping.
    func toggle(_ item: BuiltinItem) async {
        // Keep Awake routes through its duration-aware path so the cached
        // `keepAwakeState` (incl. the timed end-date) stays in sync without
        // waiting for the provider's async onChange hop. The on/off decision
        // is taken from the provider directly rather than from the MainActor
        // cache so a hotkey press at the moment of timer expiration cannot
        // read a stale `.timed` value and invert the user's intent.
        if item == .keepAwake {
            guard let provider = providers[.keepAwake] as? KeepAwakeProvider else { return }
            guard !togglesInFlight.contains(item) else { return }
            togglesInFlight.insert(item)
            defer { togglesInFlight.remove(item) }
            let current = await provider.currentState
            await setKeepAwakeDuration(
                current.isOn ? nil : KeepAwakeProvider.switchOnDuration,
                attempt: .toggle
            )
            return
        }

        // Scheduled Shutdown's on/off policy lives in its MainActor service.
        // Calling it directly keeps the read and the write in one MainActor
        // turn (no provider hop between them). The service pushes its new
        // state through `onChange` before `setArmed` returns, so the cache
        // holds what the service did rather than an optimistic `!current`.
        if item == .scheduledShutdown {
            guard !togglesInFlight.contains(item) else { return }
            togglesInFlight.insert(item)
            defer { togglesInFlight.remove(item) }
            scheduledShutdown.setArmed(!scheduledShutdown.state.isArmed)
            return
        }

        guard let provider = providers[item] as? any ToggleProvider else { return }
        guard !togglesInFlight.contains(item) else { return }
        togglesInFlight.insert(item)
        defer { togglesInFlight.remove(item) }
        do {
            let current = try await provider.readState()
            try await provider.setState(!current)
            toggleStates[item] = !current
            rebuild()
        } catch {
            reportFailure(error, of: .toggle, item: item)
            // The failure may come from a revoked permission (Dark Mode reports
            // System Events' Automation verdict live). Re-read it while the
            // in-flight guard still holds, so an open panel's row asks for the
            // permission instead of offering the same failing switch again.
            permissionStates[item] = await provider.permission
            rebuild()
        }
    }

    /// Apply a Keep Awake duration (or `nil` to turn it off). The provider's
    /// expiration callback will subsequently push the `.off` transition back
    /// through `onKeepAwakeStateChange`, but we also cache eagerly here so
    /// the panel doesn't render a stale frame between this call and the hop
    /// back to MainActor. `attempt` words the failure notice: the duration
    /// menus keep the default, and `toggle` passes `.toggle`.
    func setKeepAwakeDuration(
        _ duration: KeepAwakeDuration?,
        attempt: CommandFailure.Attempt = .applyDuration
    ) async {
        guard let provider = providers[.keepAwake] as? KeepAwakeProvider else { return }
        do {
            try await provider.apply(duration)
        } catch {
            reportFailure(error, of: attempt, item: .keepAwake)
            // Fall through — the same resync block runs on success and
            // failure, so the cached row state always reflects whatever the
            // provider actually holds rather than what we optimistically
            // hoped to set.
        }
        let state = await provider.currentState
        keepAwakeState = state
        toggleStates[.keepAwake] = state.isOn
        rebuild()
    }

    /// Callback target wired into `KeepAwakeProvider.onChange`. Invoked on the
    /// MainActor when the provider's state transitions for any reason —
    /// explicit mutation, hotkey, or timed expiration.
    func onKeepAwakeStateChange(_ state: KeepAwakeState) {
        keepAwakeState = state
        toggleStates[.keepAwake] = state.isOn
        rebuild()
    }

    /// Apply a Scheduled Shutdown duration (or `nil` to cancel). The service
    /// pushes the new state through `onChange` before returning, so the panel
    /// never renders a stale frame.
    func setScheduledShutdownDuration(_ duration: ScheduledShutdownDuration?) async {
        if let duration {
            scheduledShutdown.arm(duration)
        } else {
            scheduledShutdown.cancel()
        }
    }

    /// Callback target that `bootstrap` subscribes to the service's `onChange`.
    func onScheduledShutdownStateChange(_ state: ScheduledShutdownState) {
        scheduledShutdownState = state
        toggleStates[.scheduledShutdown] = state.isArmed
        rebuild()
    }

    /// Run a one-shot action. A provider error is logged and shown once as a
    /// failure notice (`reportFailure`); a provider that reports its own
    /// outcome returns normally instead.
    ///
    /// Guarded against overlapping calls: a second invocation for the same item while the
    /// first is mid-flight is dropped. Actor isolation alone does not serialize runs — an
    /// `actor` provider yields its executor at every `await`.
    func run(_ item: BuiltinItem) async {
        guard let provider = providers[item] as? any ActionProvider else { return }
        guard !actionsInFlight.contains(item) else { return }
        actionsInFlight.insert(item)
        defer { actionsInFlight.remove(item) }
        do {
            try await provider.run()
        } catch {
            reportFailure(error, of: .run, item: item)
        }
    }

    var recentCommands: [BuiltinItem] {
        RecentCommands.load(from: defaults).items.filter(visibleCommands.contains)
    }

    func recordUse(of item: BuiltinItem, at date: Date = .now) {
        let available = visibleCommands
        guard available.contains(item) else { return }
        var recents = RecentCommands.load(from: defaults)
        recents.recordUse(of: item, at: date, available: available)
        recents.save(to: defaults)
    }

    private var visibleCommands: Set<BuiltinItem> {
        Set(
            topLevelEntries
                .filter { $0.isVisible && ($0.kind == .action || $0.kind == .submenu) }
                .compactMap(\.builtinItem)
        )
    }

    /// Logs an error a provider threw out of `run`, `toggle` or
    /// `setKeepAwakeDuration`, then shows its notice, if any. The attempt, the
    /// item key and the error's case and code are public, so a release build's
    /// log still says what failed; the full error, which can carry tool output
    /// or a script message, stays private.
    private func reportFailure(
        _ error: any Error,
        of attempt: CommandFailure.Attempt,
        item: BuiltinItem
    ) {
        logger.error(
            """
            \(attempt.rawValue, privacy: .public) \(item.rawValue, privacy: .public) failed: \
            \(CommandFailure.logSummary(of: error), privacy: .public) \
            \(String(describing: error), privacy: .private)
            """
        )
        if let toast = CommandFailure.toast(for: error, command: item, attempt: attempt) {
            presentToast(toast)
        }
    }

    /// Watches `LocalizationManager.preference` so cached, localized fields
    /// (e.g. `PanelEntry.subtitle`) refresh the moment the user switches
    /// language. `withObservationTracking` fires once per change; the loop
    /// re-registers after each rebuild so subsequent changes are also caught.
    ///
    /// Cancels any prior observation task so repeated `bootstrap()` calls
    /// (test harnesses) don't stack concurrent loops.
    private func observeLanguageChanges() {
        languageObservationTask?.cancel()
        languageObservationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    withObservationTracking {
                        _ = LocalizationManager.shared.preference
                    } onChange: {
                        cont.resume()
                    }
                }
                guard !Task.isCancelled, let self else { return }
                self.rebuild()
            }
        }
    }

    /// Look up a KeyBinding by id from the SwiftData store.
    func binding(id: UUID) -> KeyBinding? {
        guard let container = modelContainer else { return nil }
        let context = container.mainContext
        let descriptor = FetchDescriptor<KeyBinding>(predicate: #Predicate { $0.id == id })
        return try? context.fetch(descriptor).first
    }

    // MARK: - Mutations

    /// Standard mutation tail. Operations that must report save failures save
    /// explicitly, then use the same publication path after success.
    private func persistMutation(refreshingHotkeys: Bool = true) {
        guard let container = modelContainer else { return }
        try? container.mainContext.save()
        publishMutation(refreshingHotkeys: refreshingHotkeys)
    }

    /// Rebuild views, refresh hotkeys unless only ordering changed, and notify sync.
    private func publishMutation(refreshingHotkeys: Bool = true) {
        rebuild()
        if refreshingHotkeys { refreshHotkeys() }
        NotificationCenter.default.post(name: .portableConfigDidChange, object: nil)
    }

    /// Update visibility for a built-in.
    func setBuiltinVisibility(_ item: BuiltinItem, isVisible: Bool) {
        guard let container = modelContainer else { return }
        let context = container.mainContext
        let key = item.rawValue
        if let pref = try? context.fetch(
            FetchDescriptor<BuiltinPreference>(predicate: #Predicate { $0.itemKey == key })
        ).first {
            pref.isVisible = isVisible
            persistMutation()
        }
    }

    /// Update hotkey for a built-in. Pass nil to clear.
    func setBuiltinHotkey(_ item: BuiltinItem, hotkey: HotkeyDescriptor?) {
        guard let container = modelContainer else { return }
        let context = container.mainContext
        let key = item.rawValue
        if let pref = try? context.fetch(
            FetchDescriptor<BuiltinPreference>(predicate: #Predicate { $0.itemKey == key })
        ).first {
            pref.keyCode = hotkey?.keyCode
            pref.modifierFlags = hotkey?.modifierFlags
            persistMutation()
        }
    }

    /// Update KeyBinding hotkey, or clear it when `hotkey` is nil.
    ///
    /// Setting a non-nil hotkey flips `isEnabled = true` so newly-added rows
    /// (created via the settings UI with the sentinel `isEnabled: false`) become
    /// active as soon as the user records a hotkey; clearing resets the row back
    /// to the unbound sentinel (`keyCode = -1`, `isEnabled = false`).
    func updateAppShortcut(id: UUID, hotkey: HotkeyDescriptor?) {
        guard let binding = binding(id: id) else { return }
        if let hk = hotkey {
            binding.keyCode = hk.keyCode
            binding.modifierFlags = hk.modifierFlags
            binding.isEnabled = true
        } else {
            binding.keyCode = -1
            binding.modifierFlags = 0
            binding.isEnabled = false
        }
        persistMutation()
    }

    /// Migrate the exact modifier set rendered as Hyper, including retained disabled
    /// bindings. Validate the whole batch before writing so no shortcut is stolen.
    func remapHyperAppShortcuts(
        from oldFlags: Int,
        to newFlags: Int,
        paletteHotkey: HotkeyDescriptor?
    ) throws {
        guard oldFlags != newFlags, oldFlags != 0, newFlags != 0 else { return }
        guard let container = modelContainer else {
            throw HyperAppShortcutMigrationError.storeUnavailable
        }
        let context = container.mainContext
        let bindings = try context.fetch(FetchDescriptor<KeyBinding>())
        let migrating = bindings.filter { $0.keyCode >= 0 && $0.modifierFlags == oldFlags }
        guard !migrating.isEmpty else { return }
        let prefs = try context.fetch(FetchDescriptor<BuiltinPreference>())
        let quicklinks = try context.fetch(FetchDescriptor<Quicklink>())
        let occupied = Set(HotkeyCoordinator.compile(
            bindings: bindings.filter { $0.isEnabled && $0.modifierFlags != oldFlags },
            prefs: prefs,
            quicklinks: quicklinks,
            paletteHotkey: paletteHotkey,
            availableCommands: Set(BuiltinItem.allCases.filter { commandAvailability($0) })
        ).map { HotkeyDescriptor(keyCode: $0.keyCode, modifierFlags: $0.modifierFlags) })
        for binding in migrating where binding.isEnabled {
            let replacement = HotkeyDescriptor(keyCode: binding.keyCode, modifierFlags: newFlags)
            if occupied.contains(replacement) {
                throw HyperAppShortcutMigrationError.conflict(replacement)
            }
        }
        for binding in migrating { binding.modifierFlags = newFlags }
        do {
            try context.save()
        } catch {
            for binding in migrating { binding.modifierFlags = oldFlags }
            throw error
        }
        publishMutation()
    }

    /// Reorder the top-level entries as one flat list. Reassigns a global
    /// `displayOrder` (stride 100) across the passed order; window-layout
    /// children (partitioned into `windowLayoutChildren`, never present in
    /// `newOrder`) keep their own order untouched.
    func reorderTopLevel(by newOrder: [BuiltinItem]) {
        guard let container = modelContainer else { return }
        let context = container.mainContext
        guard let prefs = try? context.fetch(FetchDescriptor<BuiltinPreference>()) else { return }
        let prefsByKey = Dictionary(uniqueKeysWithValues: prefs.map { ($0.itemKey, $0) })
        var order: Double = 100
        for item in newOrder {
            if let pref = prefsByKey[item.rawValue] {
                pref.displayOrder = order
                order += 100
            }
        }
        persistMutation()
    }

    /// Reorder app shortcuts by new id array (ordered).
    func reorderAppShortcuts(by newOrder: [UUID]) {
        guard modelContainer != nil else { return }
        var order: Double = 100
        for id in newOrder {
            if let binding = binding(id: id) {
                binding.displayOrder = order
                order += 100
            }
        }
        persistMutation(refreshingHotkeys: false)
    }

    /// Reorder the four window-layout children by new keys array (ordered).
    ///
    /// Rewrites `BuiltinPreference.displayOrder` for each window child in
    /// 100-step increments so the popover reflects the user's drag order
    /// from the Settings panel. Non-window keys in `newOrder` are ignored.
    func reorderWindowChildren(by newOrder: [BuiltinItem]) {
        guard let container = modelContainer else { return }
        let context = container.mainContext
        guard let prefs = try? context.fetch(FetchDescriptor<BuiltinPreference>()) else { return }
        let prefsByKey = Dictionary(uniqueKeysWithValues: prefs.map { ($0.itemKey, $0) })
        var order: Double = 100
        for item in newOrder {
            guard Self.windowLayoutChildKeys.contains(item) else { continue }
            if let pref = prefsByKey[item.rawValue] {
                pref.displayOrder = order
                order += 100
            }
        }
        persistMutation()
    }

    /// Find which active hotkey source currently owns `hotkey`, across app
    /// shortcuts, available built-in commands (including hidden brightness ±),
    /// Quicklinks, and the Command Palette hotkey.
    func hotkeyConflict(
        for hotkey: HotkeyDescriptor,
        excluding: HotkeyConflictOwner.Target? = nil,
        paletteHotkey: HotkeyDescriptor? = CommandPaletteService.shared.hotkey
    ) -> HotkeyConflictOwner? {
        for entry in topLevelEntries + appShortcutChildren + windowLayoutChildren {
            guard entry.hotkey == hotkey else { continue }
            let owner: HotkeyConflictOwner
            switch entry.source {
            case .builtin(let item):
                owner = .builtin(item)
            case .appShortcut(let id):
                owner = .appShortcut(id: id, appName: entry.title)
            default:
                continue
            }
            if owner.target != excluding {
                return owner
            }
        }

        if let container = modelContainer {
            let context = container.mainContext
            if let prefs = try? context.fetch(FetchDescriptor<BuiltinPreference>()) {
                for pref in prefs {
                    guard let item = BuiltinItem(rawValue: pref.itemKey),
                          item.kind == .hiddenHotkey,
                          commandAvailability(item),
                          let code = pref.keyCode,
                          let mods = pref.modifierFlags,
                          HotkeyDescriptor(keyCode: code, modifierFlags: mods) == hotkey else { continue }
                    let owner = HotkeyConflictOwner.builtin(item)
                    if owner.target != excluding {
                        return owner
                    }
                }
            }

            if container.schema.entities.contains(where: { $0.name == String(describing: Quicklink.self) }),
               let quicklinks = try? context.fetch(
                   FetchDescriptor<Quicklink>(
                       sortBy: [SortDescriptor(\.displayOrder), SortDescriptor(\.createdAt)]
                   )
               ) {
                for quicklink in quicklinks {
                    guard quicklink.hotkeyDescriptor == hotkey else { continue }
                    let owner = HotkeyConflictOwner.quicklink(
                        id: quicklink.id,
                        title: quicklink.displayName
                    )
                    if owner.target != excluding {
                        return owner
                    }
                }
            }
        }

        if paletteHotkey == hotkey, excluding != .commandPalette {
            return .commandPalette
        }

        return nil
    }

    /// Clear the hotkey owned by `target` through its authoritative store so
    /// replacement keeps UI state, persistence, and hotkey snapshots aligned.
    func clearConflictingHotkey(
        _ target: HotkeyConflictOwner.Target,
        clearQuicklink: @MainActor (UUID) -> Void = { QuicklinkStore.shared.clearHotkey(id: $0) },
        clearPaletteHotkey: @MainActor () -> Void = { CommandPaletteService.shared.setHotkey(nil) }
    ) {
        switch target {
        case .builtin(let item):
            setBuiltinHotkey(item, hotkey: nil)
        case .appShortcut(let id):
            updateAppShortcut(id: id, hotkey: nil)
        case .quicklink(let id):
            clearQuicklink(id)
        case .commandPalette:
            clearPaletteHotkey()
        }
    }

    /// Create a new app shortcut row from an app picker selection.
    ///
    /// The new row is inserted with `isEnabled: false` and `keyCode: -1` as a sentinel,
    /// meaning it appears in the submenu but doesn't fire until the user records a hotkey
    /// via `updateAppShortcut(id:hotkey:)` (which flips `isEnabled = true`). If a row
    /// already claims `appBundleID`, its id is returned instead of inserting a duplicate.
    /// Returns the row's id, or nil before the store is bootstrapped.
    @discardableResult
    func addAppShortcut(appBundleID: String, appName: String, appPath: String) -> UUID? {
        guard let container = modelContainer else { return nil }
        let context = container.mainContext
        if !appBundleID.isEmpty,
           let existing = (try? context.fetch(FetchDescriptor<KeyBinding>()))?.first(where: {
               $0.appBundleID == appBundleID
           }) {
            return existing.id
        }
        let nextOrder = (appShortcutChildren.map(\.displayOrder).max() ?? 0) + 100
        let new = KeyBinding(
            keyCode: -1,
            modifierFlags: 0,
            appBundleID: appBundleID,
            appName: appName,
            appPath: appPath,
            isEnabled: false,
            isVisible: true,
            displayOrder: nextOrder
        )
        context.insert(new)
        persistMutation()
        return new.id
    }

    /// Delete an app shortcut by id.
    func deleteAppShortcut(id: UUID) {
        guard let binding = binding(id: id), let container = modelContainer else { return }
        container.mainContext.delete(binding)
        persistMutation()
    }

    func appShortcutRecords() -> [AppShortcutRecord] {
        cachedAppShortcutRecords
    }

    /// Point app shortcuts whose recorded app moved at the installed copy with
    /// the same bundle identifier. The recorded name follows the app so every
    /// surface shows what is installed; the hotkey and row settings are kept.
    func relocateAppShortcuts(_ moves: [UUID: InstalledApp]) {
        var changed = false
        for (id, app) in moves {
            guard let binding = binding(id: id), binding.appBundleID == app.bundleID,
                  binding.appPath != app.path || binding.appName != app.displayName
            else { continue }
            binding.appPath = app.path
            binding.appName = app.displayName
            changed = true
        }
        if changed { persistMutation() }
    }
}

struct AppShortcutRecord: Equatable, Sendable {
    let id: UUID
    let bundleID: String
    let path: String
}

enum HyperAppShortcutMigrationError: Error {
    case storeUnavailable
    case conflict(HotkeyDescriptor)
}
