import Foundation
import AppKit
import Observation

/// Stores the command palette's preferences: the global hotkey that summons
/// it and the installed apps hidden from its Applications section.
///
/// Both live in `UserDefaults` (no SwiftData migration cost). The hotkey is
/// merged by `HotkeyCoordinator.refresh()` so updates flow into the CGEvent
/// tap automatically; the palette reads the hidden apps each time it opens.
@MainActor
@Observable
final class CommandPaletteService {
    static let shared = CommandPaletteService()

    private static let keyCodeDefaultsKey = "commandPalette.hotkey.keyCode"
    private static let modifiersDefaultsKey = "commandPalette.hotkey.modifierFlags"
    nonisolated static let hiddenAppsDefaultsKey = "commandPalette.hiddenAppBundleIDs"

    private(set) var hotkey: HotkeyDescriptor?
    private(set) var hiddenAppBundleIDs: [String]
    private(set) var revision: UInt64 = 0

    private init() {
        self.hotkey = Self.readFromDefaults()
        self.hiddenAppBundleIDs = Self.readHiddenApps()
    }

    func hideApp(bundleID: String) {
        guard !hiddenAppBundleIDs.contains(bundleID) else { return }
        hiddenAppBundleIDs.append(bundleID)
        revision &+= 1
        UserDefaults.standard.set(hiddenAppBundleIDs, forKey: Self.hiddenAppsDefaultsKey)
    }

    func showApp(bundleID: String) {
        let countBefore = hiddenAppBundleIDs.count
        hiddenAppBundleIDs.removeAll { $0 == bundleID }
        guard hiddenAppBundleIDs.count != countBefore else { return }
        revision &+= 1
        UserDefaults.standard.set(hiddenAppBundleIDs, forKey: Self.hiddenAppsDefaultsKey)
    }

    func setHotkey(_ descriptor: HotkeyDescriptor?) {
        if hotkey != descriptor {
            hotkey = descriptor
            revision &+= 1
        }
        let defaults = UserDefaults.standard
        if let descriptor {
            defaults.set(descriptor.keyCode, forKey: Self.keyCodeDefaultsKey)
            defaults.set(descriptor.modifierFlags, forKey: Self.modifiersDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.keyCodeDefaultsKey)
            defaults.removeObject(forKey: Self.modifiersDefaultsKey)
        }
        HotkeyCoordinator.shared.refresh()
    }

    func reloadFromDefaults() {
        let newHotkey = Self.readFromDefaults()
        let newHidden = Self.readHiddenApps()
        if hotkey != newHotkey || hiddenAppBundleIDs != newHidden {
            hotkey = newHotkey
            hiddenAppBundleIDs = newHidden
            revision &+= 1
        }
        HotkeyCoordinator.shared.refresh()
    }

    private static func readHiddenApps() -> [String] {
        UserDefaults.standard.stringArray(forKey: hiddenAppsDefaultsKey) ?? []
    }

    private static func readFromDefaults() -> HotkeyDescriptor? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: keyCodeDefaultsKey) != nil,
              defaults.object(forKey: modifiersDefaultsKey) != nil
        else { return nil }
        let keyCode = defaults.integer(forKey: keyCodeDefaultsKey)
        let mods = defaults.integer(forKey: modifiersDefaultsKey)
        return HotkeyDescriptor(keyCode: keyCode, modifierFlags: mods)
    }
}
