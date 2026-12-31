import Foundation
import PluginInterface

struct PanelHotkeySection: Identifiable {
    enum Kind: Hashable {
        case apps
        case panel(PanelSection)
        case windows
    }

    let kind: Kind
    let entries: [PanelEntry]

    var id: Kind { kind }

    var titleKey: L10n.Key {
        switch kind {
        case .apps:               return .builtinAppShortcuts
        case .panel(let section): return section.titleKey
        case .windows:            return .builtinWindowLayout
        }
    }

    static func sections(
        topLevel: [PanelEntry],
        apps: [PanelEntry],
        brightness: [PanelEntry],
        windows: [PanelEntry]
    ) -> [PanelHotkeySection] {
        let parents = Set(topLevel.compactMap(\.builtinItem))
        var bySection = topLevel.filter { $0.builtinItem?.acceptsHotkey == true }.groupedByPanelSection()
        if parents.contains(.brightness) { bySection[.brightness] = brightness }

        var sections: [PanelHotkeySection] = []
        if parents.contains(.appShortcuts) {
            sections.append(PanelHotkeySection(kind: .apps, entries: apps))
        }
        sections += PanelSection.allCases.compactMap { section in
            bySection[section].map { PanelHotkeySection(kind: .panel(section), entries: $0) }
        }
        if parents.contains(.windowLayout) {
            sections.append(PanelHotkeySection(kind: .windows, entries: windows))
        }
        return sections
    }
}

extension [PanelHotkeySection] {
    @MainActor
    func filtered(query: String, assignedOnly: Bool, hyperFlags: Int) -> [PanelHotkeySection] {
        compactMap { section in
            let matchesSection = query.isEmpty || L(section.titleKey).localizedStandardContains(query)
            let entries = section.entries.filter { entry in
                if assignedOnly, entry.hotkey == nil { return false }
                return matchesSection || [
                    entry.localizedTitle(),
                    entry.panelLabel(),
                    entry.hotkey?.displayString(hyperFlags: hyperFlags) ?? "",
                ].contains { $0.localizedStandardContains(query) }
            }
            return entries.isEmpty ? nil : PanelHotkeySection(kind: section.kind, entries: entries)
        }
    }
}

extension BuiltinItem {
    var acceptsHotkey: Bool {
        switch kind {
        case .toggle, .action, .hiddenHotkey: return true
        case .submenu:                        return self == .cpuControl
        case .brightnessControl:              return false
        }
    }
}
