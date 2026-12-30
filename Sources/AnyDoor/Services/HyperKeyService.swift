import Foundation
import AppKit
import OSLog
import Observation
import Carbon
import PluginSupport

private let logger = Logger(subsystem: "dev.bybee.AnyDoor", category: "hyperKey.service")

@MainActor
@Observable
final class HyperKeyService {
    static let shared = HyperKeyService()

    static let watchdogInterval: TimeInterval = 30
    static let watchdogTolerance: TimeInterval = 5

    private let defaults: UserDefaults
    private let controller: HyperKeyController
    private let remapAppShortcuts: @MainActor (Int, Int) throws -> Void
    private let reportShortcutError: @MainActor (String) -> Void
    private let tapHealthProvider: @MainActor () -> HotkeyService.TapHealth
    private let triggerKey = "hyperKey.trigger"
    private let quickPressKey = "hyperKey.quickPress"
    private let includeShiftKey = "hyperKey.includeShift"

    private(set) var trigger: HyperKeyTrigger
    private(set) var quickPress: HyperKeyQuickPress
    private(set) var includeShift: Bool

    private(set) var isActive: Bool = false
    private(set) var isApplying: Bool = false
    private(set) var lastError: HyperKeyError?
    private(set) var isSecureInputEnabled = IsSecureEventInputEnabled()
    private(set) var secureInputHolder: SecureInputHolder?

    private var mutationToken: UInt64 = 0
    private var watchdogTimer: Timer?

    var isWatchdogActive: Bool {
        watchdogTimer?.isValid == true
    }

    var watchdogTimerInterval: TimeInterval? {
        watchdogTimer?.isValid == true ? watchdogTimer?.timeInterval : nil
    }

    var watchdogTimerTolerance: TimeInterval? {
        watchdogTimer?.isValid == true ? watchdogTimer?.tolerance : nil
    }

    var hyperModifierFlags: Int {
        guard trigger != .none, isActive else { return 0 }
        return Self.modifierFlags(includeShift: includeShift)
    }

    private static func modifierFlags(includeShift: Bool) -> Int {
        let base = CGEventFlags.maskControl.rawValue
            | CGEventFlags.maskAlternate.rawValue
            | CGEventFlags.maskCommand.rawValue
        return Int(base | (includeShift ? CGEventFlags.maskShift.rawValue : 0))
    }

    var virtualKeyCode: Int {
        isActive ? HyperKeyVirtualKey.f19.keyCode : -1
    }

    init(
        defaults: UserDefaults = .standard,
        controller: HyperKeyController = .shared,
        remapAppShortcuts: @escaping @MainActor (Int, Int) throws -> Void = {
            try PanelStore.shared.remapHyperAppShortcuts(
                from: $0, to: $1, paletteHotkey: CommandPaletteService.shared.hotkey
            )
        },
        reportShortcutError: @escaping @MainActor (String) -> Void = {
            ToastPresenter.shared.show(.failure($0))
        },
        tapHealthProvider: @escaping @MainActor () -> HotkeyService.TapHealth = {
            HotkeyService.shared.tapHealth
        }
    ) {
        self.defaults = defaults
        self.controller = controller
        self.remapAppShortcuts = remapAppShortcuts
        self.reportShortcutError = reportShortcutError
        self.tapHealthProvider = tapHealthProvider
        let raw = defaults.string(forKey: triggerKey) ?? HyperKeyTrigger.none.rawValue
        self.trigger = HyperKeyTrigger(rawValue: raw) ?? .none
        let qpRaw = defaults.string(forKey: quickPressKey) ?? HyperKeyQuickPress.doesNothing.rawValue
        self.quickPress = HyperKeyQuickPress(rawValue: qpRaw) ?? .doesNothing
        self.includeShift = defaults.object(forKey: includeShiftKey) as? Bool ?? true
    }

    /// Called once from AppDelegate after HotkeyService is up. Runs Phase 2
    /// (gated apply) and starts the watchdog only when a trigger is configured.
    func bootstrapAfterTap() async {
        refreshSecureInputStatus()
        if self === Self.shared {
            HotkeyService.shared.onTapHealthChanged = { [weak self] in
                self?.handleTapHealthChanged()
            }
        }
        reconcileWatchdog()
        guard trigger != .none else { return }
        await applyCurrent()
    }

    /// Secure Input blocks keyboard delivery even while the event tap is enabled.
    /// Keep this separate from tap health: it must not clear the user's HID mapping.
    func refreshSecureInputStatus() {
        isSecureInputEnabled = IsSecureEventInputEnabled()
        secureInputHolder = isSecureInputEnabled
            ? SecureInputOwner.currentHolder()
            : nil
    }

    func setTrigger(_ new: HyperKeyTrigger) async {
        mutationToken &+= 1
        let myToken = mutationToken
        trigger = new
        defaults.set(new.rawValue, forKey: triggerKey)
        reconcileWatchdog()
        await drive(token: myToken)
    }

    func setQuickPress(_ new: HyperKeyQuickPress) async {
        quickPress = new
        defaults.set(new.rawValue, forKey: quickPressKey)
        pushConfig()
    }

    func setIncludeShift(_ new: Bool) async {
        guard includeShift != new else { return }
        do {
            try remapAppShortcuts(
                Self.modifierFlags(includeShift: includeShift),
                Self.modifierFlags(includeShift: new)
            )
        } catch HyperAppShortcutMigrationError.conflict(let hotkey) {
            reportShortcutError(L(.settingsGeneralHyperKeyShortcutConflict, hotkey.displayString))
            return
        } catch {
            reportShortcutError(L(.settingsGeneralHyperKeyShortcutUpdateFailed))
            return
        }
        includeShift = new
        defaults.set(new, forKey: includeShiftKey)
        pushConfig()
    }

    /// Re-read trigger/quickPress/includeShift from UserDefaults after an
    /// external write (config import) and re-apply the HID mapping.
    func reloadFromDefaults() async {
        let raw = defaults.string(forKey: triggerKey) ?? HyperKeyTrigger.none.rawValue
        trigger = HyperKeyTrigger(rawValue: raw) ?? .none
        let qpRaw = defaults.string(forKey: quickPressKey) ?? HyperKeyQuickPress.doesNothing.rawValue
        quickPress = HyperKeyQuickPress(rawValue: qpRaw) ?? .doesNothing
        includeShift = defaults.object(forKey: includeShiftKey) as? Bool ?? true
        // Config Sync calls this from a periodic tick that stopping sync
        // cancels. Re-apply in a task of its own so that cancellation cannot
        // terminate hidutil midway: drive() would take the CancellationError
        // for a hidutil failure and reset the user's trigger.
        await Task { await applyCurrent() }.value
    }

    private func drive(token: UInt64) async {
        isApplying = true
        defer {
            isApplying = false
            reconcileWatchdog()
        }

        switch trigger {
        case .none:
            do {
                try await controller.clear()
                guard token == mutationToken else { return }
                isActive = false
                lastError = nil
                pushConfig()
            } catch let err as HyperKeyError {
                guard token == mutationToken else { return }
                lastError = err
                isActive = false
                pushConfig()
            } catch {
                guard token == mutationToken else { return }
                lastError = .hidutilFailed(stderr: String(describing: error))
                isActive = false
                pushConfig()
            }
        default:
            let health = tapHealthProvider()
            if case .failed = health {
                lastError = .tapNotRunning
                isActive = false
                pushConfig()
                return
            }
            do {
                _ = try await controller.apply(trigger: trigger, virtualKey: .f19)
                guard token == mutationToken else { return }
                isActive = true
                lastError = nil
                pushConfig()
            } catch let err as HyperKeyError {
                guard token == mutationToken else { return }
                lastError = err
                isActive = false
                trigger = .none
                defaults.set(HyperKeyTrigger.none.rawValue, forKey: triggerKey)
                pushConfig()
            } catch {
                guard token == mutationToken else { return }
                lastError = .hidutilFailed(stderr: String(describing: error))
                isActive = false
                trigger = .none
                defaults.set(HyperKeyTrigger.none.rawValue, forKey: triggerKey)
                pushConfig()
            }
        }
    }

    private func applyCurrent() async {
        mutationToken &+= 1
        await drive(token: mutationToken)
    }

    private func pushConfig() {
        HotkeyService.shared.updateHyperConfig(
            virtualKey: virtualKeyCode,
            flags: hyperModifierFlags,
            quickPress: quickPress
        )
    }

    // MARK: - Watchdog

    private func reconcileWatchdog() {
        if trigger == .none {
            stopWatchdog()
        } else if watchdogTimer?.isValid != true {
            startWatchdog()
        }
    }

    private func startWatchdog() {
        watchdogTimer?.invalidate()
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.watchdogInterval,
            repeats: true
        ) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            MainThreadIsolation.run {
                self.watchdogTick()
            }
        }
        timer.tolerance = Self.watchdogTolerance
        watchdogTimer = timer
    }

    func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    private func handleTapHealthChanged() {
        guard trigger != .none else { return }
        watchdogTick()
    }

    func watchdogTick() {
        guard trigger != .none else {
            stopWatchdog()
            return
        }
        refreshSecureInputStatus()
        let health = tapHealthProvider()

        switch health {
        case .failed:
            if isActive {
                logger.error("Tap health failed, emergency clearing hyper mapping")
                mutationToken &+= 1
                let myToken = mutationToken
                Task { @MainActor in
                    try? await controller.clear()
                    guard myToken == mutationToken else { return }
                    isActive = false
                    lastError = .tapNotRunning
                    pushConfig()
                }
            }
        case .healthy:
            if !isActive && lastError == .tapNotRunning {
                Task { await applyCurrent() }
            }
        case .suspendedByRecorder, .transientlyDown:
            break
        }
    }
}
