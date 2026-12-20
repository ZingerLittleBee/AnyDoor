import Foundation
import AppKit
import PluginInterface

/// One selectable entry on the command palette's second level. `perform` runs the
/// action (delegating to the relevant service); it is not `Sendable`, so options
/// live only on the MainActor (held by `CommandPaletteState`), never inside the
/// value-typed `PanelEntry`.
/// Display text for a destructive-action confirmation shown before `perform`
/// runs. Pure value type so builders stay unit-testable.
struct CommandPaletteConfirmation: Equatable {
    let title: String
    let message: String
    let confirmLabel: String
}

struct CommandPaletteOption: Identifiable {
    enum Role { case normal, destructive }

    let id: String
    let title: String
    let subtitle: String?
    let symbol: String
    let role: Role
    let isChecked: Bool
    let actionLabel: String?
    /// Run in place and rebuild the current options instead of dismissing.
    let staysOpen: Bool
    /// A Command-key equivalent moves this action into the fixed options footer.
    let footerShortcut: String?
    /// When non-nil, committing this option asks for confirmation (showing this
    /// descriptor) before running `perform`.
    let confirmation: CommandPaletteConfirmation?
    let perform: @MainActor () async -> Void

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        symbol: String,
        role: Role = .normal,
        isChecked: Bool = false,
        actionLabel: String? = nil,
        staysOpen: Bool = false,
        footerShortcut: String? = nil,
        confirmation: CommandPaletteConfirmation? = nil,
        perform: @escaping @MainActor () async -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.role = role
        self.isChecked = isChecked
        self.actionLabel = actionLabel
        self.staysOpen = staysOpen
        self.footerShortcut = footerShortcut
        self.confirmation = confirmation
        self.perform = perform
    }
}

/// The Core's second-level option builders. Which commands expose a second
/// level is declared by registration in `CommandPaletteExtensions.core()`
/// below; the pure per-item builders here take already-fetched state so they
/// unit test without singletons.
@MainActor
enum CommandPaletteOptions {

    // MARK: - Pure per-item builders

    static func keepAwakeOptions(isOn: Bool) -> [CommandPaletteOption] {
        var options: [CommandPaletteOption] = [
            CommandPaletteOption(
                id: "keepAwake.indefinite", title: L(.keepAwakeDurationIndefinite),
                symbol: "infinity",
                perform: { await PanelStore.shared.setKeepAwakeDuration(.indefinite) }
            ),
        ] + KeepAwakePreset.timed.map(keepAwakeDuration)
        if isOn {
            options.append(CommandPaletteOption(
                id: "keepAwake.off", title: L(.keepAwakeDurationTurnOff),
                symbol: "xmark.circle", role: .destructive,
                perform: { await PanelStore.shared.setKeepAwakeDuration(nil) }
            ))
        }
        return options
    }

    private static func keepAwakeDuration(_ preset: KeepAwakePreset) -> CommandPaletteOption {
        let duration = preset.duration
        return CommandPaletteOption(
            id: "keepAwake.\(preset.minutes)", title: L(preset.titleKey), symbol: "clock",
            perform: { await PanelStore.shared.setKeepAwakeDuration(duration) }
        )
    }

    static func scheduledShutdownOptions(isArmed: Bool) -> [CommandPaletteOption] {
        var options: [CommandPaletteOption] = [
            shutdownDuration(id: "scheduledShutdown.15", minutes: 15, titleKey: .scheduledShutdownDuration15Min),
            shutdownDuration(id: "scheduledShutdown.30", minutes: 30, titleKey: .scheduledShutdownDuration30Min),
            shutdownDuration(id: "scheduledShutdown.60", minutes: 60, titleKey: .scheduledShutdownDuration1Hour),
            shutdownDuration(id: "scheduledShutdown.120", minutes: 120, titleKey: .scheduledShutdownDuration2Hour),
        ]
        if isArmed {
            options.append(CommandPaletteOption(
                id: "scheduledShutdown.cancel", title: L(.scheduledShutdownDurationCancel),
                symbol: "xmark.circle", role: .destructive,
                perform: { await PanelStore.shared.setScheduledShutdownDuration(nil) }
            ))
        }
        return options
    }

    private static func shutdownDuration(id: String, minutes: Int, titleKey: L10n.Key) -> CommandPaletteOption {
        CommandPaletteOption(
            id: id, title: L(titleKey), symbol: "clock",
            perform: { await PanelStore.shared.setScheduledShutdownDuration(.minutes(minutes)) }
        )
    }

    /// Discrete brightness steps applied to every external DDC display. Returns
    /// nil when no such display exists so the command is omitted from the palette.
    static func brightnessOptions(displays: [DisplayInfo]) -> [CommandPaletteOption]? {
        guard displays.contains(where: \.supportsDDC) else { return nil }
        return [0, 25, 50, 75, 100].map { percent in
            CommandPaletteOption(
                id: "brightness.\(percent)",
                title: L(.commandPaletteBrightnessLevel, percent),
                symbol: "sun.max",
                perform: {
                    let level = Float(percent) / 100
                    for display in DisplayBrightnessService.shared.displays where display.supportsDDC {
                        DisplayBrightnessService.shared.setBrightness(level, for: display.id)
                    }
                }
            )
        }
    }

    /// One option per listening port (sorted by port, then process name, then
    /// pid). Selecting a row kills the owning process and shows the standard
    /// kill toast. The id is unique because `PortRecord` identity is (pid, port).
    static func portOptions(records: [PortRecord]) -> [CommandPaletteOption] {
        records.sorted(by: portSort).map { record in
            CommandPaletteOption(
                id: "port.\(record.pid).\(record.port)",
                title: record.processName,
                subtitle: L(.commandPalettePortSubtitle, String(record.port), String(record.pid)),
                symbol: "xmark.circle.fill",
                confirmation: portKillConfirmation(for: record),
                perform: {
                    let result = await PortInventory.shared.kill(pid: record.pid)
                    ToastPresenter.shared.show(
                        CommandPalettePortKillToast.style(for: record, result: result)
                    )
                }
            )
        }
    }

    /// The Raycast-style confirmation shown before a port's process is killed.
    /// Shared by the drill-in port options and the root numeric-search rows so
    /// both kill paths read identically.
    static func portKillConfirmation(for record: PortRecord) -> CommandPaletteConfirmation {
        CommandPaletteConfirmation(
            title: L(.commandPalettePortKillConfirmTitle),
            message: L(.commandPalettePortKillConfirmMessage,
                       record.processName, String(record.port), String(record.pid)),
            confirmLabel: L(.commandPalettePortKillConfirmButton)
        )
    }

    private static func portSort(_ lhs: PortRecord, _ rhs: PortRecord) -> Bool {
        if lhs.port != rhs.port { return lhs.port < rhs.port }
        let nameOrder = lhs.processName.localizedCaseInsensitiveCompare(rhs.processName)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return lhs.pid < rhs.pid
    }

    /// One option per output format (checkmark marks the current default).
    /// Selecting a format remembers it as the default and immediately samples a
    /// color in that format (delegating to the existing Pick Color action).
    static func colorFormatOptions(current: ColorFormat) -> [CommandPaletteOption] {
        ColorFormat.allCases.map { format in
            CommandPaletteOption(
                id: "pickColor.\(format.rawValue)",
                title: L(colorFormatTitleKey(format)),
                symbol: "eyedropper",
                isChecked: format == current,
                perform: {
                    ColorFormat.current = format
                    await PanelStore.shared.run(.pickColor)
                }
            )
        }
    }

    /// One option per delay duration (3 s / 5 s / 10 s). Selecting a delay
    /// persists it as the default and immediately starts a timed region capture.
    static func captureTimerOptions() -> [CommandPaletteOption] {
        [3, 5, 10].map { seconds in
            CommandPaletteOption(
                id: "captureTimer.delay\(seconds)",
                title: L(.captureDelaySeconds, seconds),
                symbol: "timer",
                perform: {
                    CaptureSettings.shared.setDelaySeconds(seconds)
                    CaptureCoordinator.shared.capture(CaptureRequest(mode: .region, delay: seconds))
                }
            )
        }
    }

    private static func colorFormatTitleKey(_ format: ColorFormat) -> L10n.Key {
        switch format {
        case .hex: return .colorFormatHex
        case .rgb: return .colorFormatRGB
        case .hsl: return .colorFormatHSL
        case .swiftUI: return .colorFormatSwiftUI
        case .css: return .colorFormatCSS
        }
    }

    static func cpuControlOptions(store: CPUControlStore) -> [CommandPaletteOption] {
        let topology = store.topology
        let pCount = max(1, topology.performanceCores)
        let balancedCores = max(1, min(pCount, pCount / 2))
        let quietCores = pCount >= 12 ? 4 : max(1, pCount / 3)

        var options: [CommandPaletteOption] = [
            CommandPaletteOption(
                id: "cpu.openWindow",
                title: L(.cpuPaletteOpenWindow),
                subtitle: topology.shortSummary,
                symbol: "macwindow.badge.plus",
                staysOpen: false,
                perform: { CPUMonitorWindowController.shared.show() }
            ),
            CommandPaletteOption(
                id: "cpu.cap.unlimited",
                title: L(.cpuPaletteGlobalCap, L(.cpuPresetUnlimited)),
                subtitle: topology.shortSummary,
                symbol: "cpu",
                isChecked: store.globalCoreCap >= topology.totalCores,
                staysOpen: true,
                perform: { await CPUControlStore.shared.setGlobalCoreCap(topology.totalCores) }
            ),
            CommandPaletteOption(
                id: "cpu.cap.balanced",
                title: L(.cpuPaletteGlobalCap, "\(L(.cpuPresetBalanced)) (\(L(.cpuCoresCount, balancedCores)))"),
                subtitle: L(.cpuGlobalCapFootnote),
                symbol: "dial.medium",
                isChecked: store.globalCoreCap == balancedCores,
                staysOpen: true,
                perform: { await CPUControlStore.shared.setGlobalCoreCap(balancedCores) }
            ),
            CommandPaletteOption(
                id: "cpu.cap.quiet",
                title: L(.cpuPaletteGlobalCap, "\(L(.cpuPresetQuiet)) (\(L(.cpuCoresCount, quietCores)))"),
                subtitle: L(.cpuGlobalCapFootnote),
                symbol: "leaf",
                isChecked: store.globalCoreCap == quietCores,
                staysOpen: true,
                perform: { await CPUControlStore.shared.setGlobalCoreCap(quietCores) }
            ),
        ]

        if !store.processes.isEmpty {
            options.append(
                CommandPaletteOption(
                    id: "cpu.batch.throttle",
                    title: L(.cpuPaletteThrottleHighCPU),
                    symbol: "leaf.fill",
                    staysOpen: true,
                    perform: { await CPUControlStore.shared.throttleHighCPUProcesses() }
                )
            )
        }

        if store.activeThrottledCount > 0 {
            options.append(
                CommandPaletteOption(
                    id: "cpu.batch.restore",
                    title: L(.cpuPaletteRestoreThrottled),
                    symbol: "arrow.uturn.backward.circle",
                    staysOpen: true,
                    perform: { await CPUControlStore.shared.restoreAllThrottledProcesses() }
                )
            )
        }

        for proc in store.processes.prefix(8) {
            let stateText = proc.isThrottled ? L(.cpuPaletteStateThrottled) : L(.cpuPaletteStateDefault)
            options.append(
                CommandPaletteOption(
                    id: "cpu.proc.\(proc.pid)",
                    title: proc.name,
                    subtitle: L(.cpuPaletteProcessSubtitle, String(proc.pid), proc.cpuPercent, stateText),
                    symbol: proc.isThrottled ? "leaf.fill" : "gauge.with.needle",
                    isChecked: proc.isThrottled,
                    staysOpen: true,
                    perform: { await CPUControlStore.shared.toggleProcessThrottle(pid: proc.pid) }
                )
            )
        }

        options.append(
            CommandPaletteOption(
                id: "cpu.restoreAllDefaults",
                title: L(.cpuFooterRestoreAll),
                symbol: "arrow.counterclockwise",
                role: .destructive,
                staysOpen: true,
                perform: { await CPUControlStore.shared.restoreAllDefaults() }
            )
        )

        return options
    }
}

extension CommandPaletteExtensions {
    /// The Core's palette declarations: every option parent and plugin row
    /// source the Core owns today. Each parent pairs its root-listing policy
    /// with a builder that gathers live state on the MainActor and
    /// dispatches to the pure per-item builders above. Native Plugins
    /// register and unregister through the same API when they claim a
    /// parent or a row source.
    static func core() -> CommandPaletteExtensions {
        let registry = CommandPaletteExtensions()
        registry.registerOptionParent(for: .keepAwake, CommandPaletteOptionParent(
            buildOptions: {
                CommandPaletteOptions.keepAwakeOptions(isOn: PanelStore.shared.keepAwakeState.isOn)
            }
        ))
        registry.registerOptionParent(for: .scheduledShutdown, CommandPaletteOptionParent(
            buildOptions: {
                CommandPaletteOptions.scheduledShutdownOptions(
                    isArmed: ScheduledShutdownService.shared.state.isArmed
                )
            }
        ))
        registry.registerOptionParent(for: .brightness, CommandPaletteOptionParent(
            listsAtRoot: { DisplayBrightnessService.shared.displays.contains(where: \.supportsDDC) },
            buildOptions: {
                CommandPaletteOptions.brightnessOptions(displays: DisplayBrightnessService.shared.displays)
            }
        ))
        registry.registerOptionParent(for: .portManager, CommandPaletteOptionParent(
            listsAtRoot: { true },
            buildOptions: {
                await PortInventory.shared.refresh()
                return CommandPaletteOptions.portOptions(records: PortInventory.shared.records)
            }
        ))
        registry.registerOptionParent(for: .cpuControl, CommandPaletteOptionParent(
            listsAtRoot: { true },
            buildOptions: {
                await CPUControlStore.shared.refreshOnce()
                return CommandPaletteOptions.cpuControlOptions(store: CPUControlStore.shared)
            }
        ))
        registry.registerOptionParent(for: .pickColor, CommandPaletteOptionParent(
            buildOptions: {
                CommandPaletteOptions.colorFormatOptions(current: ColorFormat.current)
            }
        ))
        registry.registerOptionParent(for: .captureTimer, CommandPaletteOptionParent(
            buildOptions: {
                CommandPaletteOptions.captureTimerOptions()
            }
        ))
        return registry
    }
}
